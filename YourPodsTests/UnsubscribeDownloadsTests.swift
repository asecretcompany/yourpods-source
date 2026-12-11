import XCTest
import SwiftData
@testable import YourPods

/// Keep or delete a show's downloads when it leaves the library.
@MainActor
final class UnsubscribeDownloadsTests: XCTestCase {

    private let testProfileId = "test-profile-unsub-downloads"
    private var tempDir: URL!
    private var container: ModelContainer!
    private var downloads: DownloadManager?

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-unsub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // removeSubscription and the profile-scoped subscription list read the active profile.
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
    }

    override func tearDown() async throws {
        await downloads?.waitForRecordWrites()   // drain before the directory goes
        await downloads?.waitForSettledOperations()
        downloads = nil
        container = nil
        try? FileManager.default.removeItem(at: tempDir)
        for key in ["activeProfileId", "subscriptionUrls_\(testProfileId)", "lastSubscriptionSync_\(testProfileId)",
                    "pendingSubscriptionRemovals_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)", "episodeActionMap", "syncConflictCounts", "serverProfiles"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        try await super.tearDown()
    }

    /// A subscribed show with one downloaded and one streamed episode.
    private func makeShow(policy: DownloadCleanupPolicy?, withRecord: Bool = false)
        async throws -> (PodcastManager, DownloadManager, Podcast, String) {
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcastManager = PodcastManager(modelContext: container.mainContext)
        let dm = DownloadManager(downloadsDirectory: tempDir)
        downloads = dm
        try await dm.waitUntilReady()
        podcastManager.downloadManager = dm

        let podcast = Podcast(url: "https://l.example/feed-\(UUID().uuidString)", title: "Leaving")
        var settings = PodcastSettings()
        settings.downloadCleanupPolicy = policy
        podcast.settings = settings
        container.mainContext.insert(podcast)
        let downloaded = Episode(guid: "l-down-\(UUID().uuidString)", title: "Down", audioUrl: "https://l.example/1.mp3",
                                 podcast: podcast)
        let streamed = Episode(guid: "l-stream-\(UUID().uuidString)", title: "Stream", audioUrl: "https://l.example/2.mp3",
                               podcast: podcast)
        container.mainContext.insert(downloaded)
        container.mainContext.insert(streamed)
        podcastManager.associateWithCurrentProfile(url: podcast.url)
        podcastManager.loadSubscriptions()

        let file = tempDir.appendingPathComponent("\(downloaded.guid).mp3")
        try Data(count: 16 * 1024).write(to: file)
        dm.downloadedFiles[downloaded.guid] = file
        if withRecord {
            dm.setRecord(DownloadRecord(episode: downloaded))
            await dm.waitForRecordWrites()   // the record is on disk before any delete can race it
        }
        return (podcastManager, dm, podcast, downloaded.guid)
    }

    /// A subscribed show with one episode whose download is still waiting for Wi-Fi: a task on the Wi-Fi-only
    /// session, no file. `recorded: false` starts it the way an older call site did, with no record.
    private func makeShowWithPendingDownload(policy: DownloadCleanupPolicy?, recorded: Bool = true)
        async throws -> (PodcastManager, DownloadManager, FakeDownloadTransport, Podcast, String) {
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcastManager = PodcastManager(modelContext: container.mainContext)
        let transport = FakeDownloadTransport()
        let dm = DownloadManager(downloadsDirectory: tempDir, transport: transport)
        downloads = dm
        try await dm.waitUntilReady()
        await dm.waitForSettledOperations()   // a request is decided once launch rehydration has finished
        podcastManager.downloadManager = dm

        let podcast = Podcast(url: "https://l.example/feed-\(UUID().uuidString)", title: "Leaving")
        var settings = PodcastSettings()
        settings.downloadCleanupPolicy = policy
        podcast.settings = settings
        container.mainContext.insert(podcast)
        let waiting = Episode(guid: "l-wait-\(UUID().uuidString)", title: "Waiting", audioUrl: "https://l.example/w.mp3",
                              podcast: podcast)
        container.mainContext.insert(waiting)
        podcastManager.associateWithCurrentProfile(url: podcast.url)
        podcastManager.loadSubscriptions()

        if recorded {
            dm.download(try XCTUnwrap(DownloadRequest.make(episode: waiting, p3Default: false)), cellularAllowed: false)
        } else {
            dm.downloadEpisode(guid: waiting.guid, audioUrl: "https://l.example/w.mp3", cellularAllowed: false)
        }
        await dm.waitForSettledOperations()
        XCTAssertEqual(dm.activeDownloads[waiting.guid]?.session, .wifiOnly, "precondition: the download is waiting on the Wi-Fi-only session")
        XCTAssertEqual(dm.record(for: waiting.guid) != nil, recorded, "precondition: the record is what the case says")
        return (podcastManager, dm, transport, podcast, waiting.guid)
    }

    func test_downloadedEpisodeCount_countsOnlyFilesOnDisk() async throws {
        let (podcastManager, _, podcast, _) = try await makeShow(policy: nil)
        XCTAssertEqual(podcastManager.downloadedEpisodeCount(of: podcast), 1)
    }

    func test_removeSubscription_keep_capturesPolicyAndKeepsFile() async throws {
        let (podcastManager, dm, podcast, guid) = try await makeShow(policy: .afterOneMonth)

        await podcastManager.removeSubscription(podcast, downloads: .keep)
        await dm.waitForRecordWrites()

        XCTAssertTrue(dm.isDownloaded(guid))
        XCTAssertEqual(dm.record(for: guid)?.title, "Down", "the record keeps the episode named after its row is gone")
        XCTAssertEqual(dm.record(for: guid)?.capturedCleanupPolicy, .afterOneMonth)
        let stored = try await dm.sourceMetadataStore.records()
        XCTAssertEqual(stored[guid]?.capturedCleanupPolicy, .afterOneMonth,
                       "the record reached the records file, not only the mirror")
    }

    func test_removeSubscription_delete_removesTheFilesAndTheirRecords() async throws {
        let (podcastManager, dm, podcast, guid) = try await makeShow(policy: nil, withRecord: true)

        await podcastManager.removeSubscription(podcast, downloads: .delete)
        await dm.waitForSettledOperations()   // each delete is a store transaction

        XCTAssertFalse(dm.isDownloaded(guid))
        XCTAssertNil(dm.record(for: guid))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("\(guid).mp3").path))
        let stored = try await dm.sourceMetadataStore.records()
        XCTAssertNil(stored[guid], "the record left the records file in the delete's own transaction")
    }

    func test_removeSubscription_default_keeps() async throws {
        let (podcastManager, dm, podcast, guid) = try await makeShow(policy: nil)

        await podcastManager.removeSubscription(podcast)
        await dm.waitForSettledOperations()   // nothing may have been queued for deletion

        XCTAssertTrue(dm.isDownloaded(guid), "existing callers and sync must never lose files")
    }

    // MARK: - Pending downloads

    func test_hasDownloads_isTrueForAShowWithOnlyAPendingDownload() async throws {
        let (podcastManager, _, _, podcast, _) = try await makeShowWithPendingDownload(policy: nil)
        XCTAssertEqual(podcastManager.downloadedEpisodeCount(of: podcast), 0, "precondition: nothing is on disk")
        XCTAssertTrue(podcastManager.hasDownloads(of: podcast),
                      "a waiting download is a download: the question must be asked, or Delete Downloads is never offered")
    }

    func test_hasDownloads_isFalseForAShowWithNone() async throws {
        let (podcastManager, dm, podcast, _) = try await makeShow(policy: nil)
        dm.downloadedFiles.removeAll()
        XCTAssertFalse(podcastManager.hasDownloads(of: podcast))
    }

    func test_removeSubscription_delete_cancelsTheShowsPendingDownload() async throws {
        let (podcastManager, dm, transport, podcast, guid) = try await makeShowWithPendingDownload(policy: .afterOneMonth)
        let task = try transport.lastStart(of: guid).taskIdentifier

        await podcastManager.removeSubscription(podcast, downloads: .delete)
        await dm.waitForSettledOperations()
        await dm.waitForRecordWrites()

        XCTAssertNil(dm.activeDownloads[guid], "Delete Downloads leaves no row for the show to download in the background")
        XCTAssertTrue(transport.cancelled.contains(task), "the Wi-Fi-only task is cancelled, not left for the evening")
        XCTAssertNil(dm.record(for: guid))
        let stored = try await dm.sourceMetadataStore.records()
        XCTAssertNil(stored[guid], "the record left the records file too")
    }

    func test_removeSubscription_delete_cancelsAPendingDownloadThatHasNoRecord() async throws {
        let (podcastManager, dm, transport, podcast, guid) = try await makeShowWithPendingDownload(policy: nil, recorded: false)
        let task = try transport.lastStart(of: guid).taskIdentifier

        await podcastManager.removeSubscription(podcast, downloads: .delete)
        await dm.waitForSettledOperations()

        XCTAssertNil(dm.activeDownloads[guid], "found through the show's own episodes, since no record names its show")
        XCTAssertTrue(transport.cancelled.contains(task))
    }

    func test_removeSubscription_keep_leavesThePendingDownloadRunningUnderTheShowsPolicy() async throws {
        let (podcastManager, dm, transport, podcast, guid) = try await makeShowWithPendingDownload(policy: .afterOneMonth)

        await podcastManager.removeSubscription(podcast, downloads: .keep)
        await dm.waitForSettledOperations()
        await dm.waitForRecordWrites()

        XCTAssertNotNil(dm.activeDownloads[guid], "Keep Downloads leaves the transfer to finish")
        XCTAssertTrue(transport.cancelled.isEmpty, "nothing is cancelled")
        XCTAssertEqual(dm.record(for: guid)?.capturedCleanupPolicy, .afterOneMonth,
                       "it lands under the show's policy, not the global one")
        let stored = try await dm.sourceMetadataStore.records()
        XCTAssertEqual(stored[guid]?.capturedCleanupPolicy, .afterOneMonth, "the policy reached the records file")
    }

    func test_removeSubscription_delete_leavesAnotherShowsPendingDownloadAlone() async throws {
        let (podcastManager, dm, transport, podcast, _) = try await makeShowWithPendingDownload(policy: nil)
        let other = Podcast(url: "https://other.example/feed-\(UUID().uuidString)", title: "Staying")
        container.mainContext.insert(other)
        let episode = Episode(guid: "o-wait-\(UUID().uuidString)", title: "Other", audioUrl: "https://other.example/o.mp3",
                              podcast: other)
        container.mainContext.insert(episode)
        dm.download(try XCTUnwrap(DownloadRequest.make(episode: episode, p3Default: false)), cellularAllowed: false)
        await dm.waitForSettledOperations()

        await podcastManager.removeSubscription(podcast, downloads: .delete)
        await dm.waitForSettledOperations()

        XCTAssertNotNil(dm.activeDownloads[episode.guid], "a download of a show that stays is not this show's to cancel")
        XCTAssertEqual(transport.cancelled.count, 1)
    }

    /// The files a manager knows about are the ones its launch repair found, so a sync that runs before readiness
    /// would see none, write no record, and leave the files unnamed once the cascade deletes the episode rows.
    /// The sync waits for the manager first. Here the file is found only by the repair, and the sync
    /// starts the moment the manager is built.
    func test_syncRemoval_waitsForLaunchRepair_beforeItCapturesTheShowsFiles() async throws {
        let rows: [(name: String, lastSync: Int, listsTheKeptShow: Bool, removed: Bool)] = [
            ("Step 3 (delta.remove)", 1, false, true),
            ("Step 5b (full list)", 0, true, false),
        ]
        for row in rows {
            let fixture = try DownloadSourceFixture()
            try fixture.seed()   // on disk, in the manifest: found by repair, not by anything the test sets
            container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let podcastManager = PodcastManager(modelContext: container.mainContext)
            let dm = DownloadManager(downloadsDirectory: fixture.directory, transport: FakeDownloadTransport())
            XCTAssertFalse(dm.isReady, "[\(row.name)] precondition: the manager has not finished launch repair")
            XCTAssertTrue(dm.downloadedFiles.isEmpty, "[\(row.name)] precondition: it knows no file yet")
            podcastManager.downloadManager = dm

            let leaving = Podcast(url: fixture.feed, title: "Leaving")
            var settings = PodcastSettings()
            settings.downloadCleanupPolicy = .afterOneWeek
            leaving.settings = settings
            container.mainContext.insert(leaving)
            container.mainContext.insert(Episode(guid: fixture.guid, title: "On Disk", audioUrl: fixture.audioURL, podcast: leaving))
            let kept = Podcast(url: "https://kept.invalid/feed", title: "Stays")
            container.mainContext.insert(kept)
            try container.mainContext.save()
            podcastManager.associateWithCurrentProfile(url: leaving.url)
            podcastManager.associateWithCurrentProfile(url: kept.url)
            podcastManager.loadSubscriptions()

            let client = InvariantMockSyncClient()
            await client.setServerState(row.listsTheKeptShow ? [kept.url] : [leaving.url, kept.url])
            await client.setIncrementalDelta(add: [], remove: row.removed ? [leaving.url] : [])
            podcastManager.setSyncClient(client, deviceId: "test-device")
            UserDefaults.standard.set(row.lastSync, forKey: "lastSubscriptionSync_\(testProfileId)")

            _ = try await podcastManager.syncSubscriptions()
            await dm.waitForRecordWrites()

            XCTAssertFalse(podcastManager.subscriptions.contains { $0.url == fixture.feed },
                           "[\(row.name)] precondition: the show left the library")
            XCTAssertEqual(dm.record(for: fixture.guid)?.capturedCleanupPolicy, .afterOneWeek,
                           "[\(row.name)] the file was known when the show left, so it has a record carrying the show's policy")
            try await dm.waitUntilReady()
            XCTAssertTrue(dm.isDownloaded(fixture.guid), "[\(row.name)] the file stays")
            await dm.waitForSettledOperations()
            fixture.remove()
        }
    }

    func test_syncRemovals_settleDownloadsBeforeTheShowLeaves() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/State/PodcastManager.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        // A window before each anchor, not "anywhere earlier in the file": the declaration of
        // settleDownloads is earlier than both, and would satisfy a file-wide search.
        let step3 = try XCTUnwrap(source.range(of: "await syncStore.deletePodcasts(urls: toDelete)"))
        let step3Window = source[source.index(step3.lowerBound, offsetBy: -1500)..<step3.lowerBound]
        XCTAssertTrue(step3Window.contains("settleDownloads(of: podcast, disposition: .keep)"),
                      "server removals must keep the files and write records before the cascade delete")
        XCTAssertFalse(step3Window.contains("disposition: .delete"), "a sync removal never deletes files")
        let step5b = try XCTUnwrap(source.range(of: "Disassociated from profile (deleted from another device)"))
        let step5bWindow = source[source.index(step5b.lowerBound, offsetBy: -1500)..<step5b.lowerBound]
        XCTAssertTrue(step5bWindow.contains("settleDownloads(of: podcast, disposition: .keep)"),
                      "full-list disassociations must keep the files and write records before the show leaves subscriptions")
        XCTAssertFalse(step5bWindow.contains("disposition: .delete"), "a sync disassociation never deletes files")
    }

    func test_everyUnsubscribePathInTheLibrary_asksWhenTheShowHasDownloads() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/LibraryView.swift")
        // Comments blanked, string literals kept; every #if arm is kept, because the Mac path is inside one.
        let source = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8), keepStrings: true))
        XCTAssertEqual(SourceScanning.indices(of: "hasDownloads(of:", in: Array(source)).count, 2,
                       "both .onDelete and askToUnsubscribe must look at the show's files and pending downloads before they unsubscribe")
        XCTAssertTrue(SourceScanning.indices(of: "downloadedEpisodeCount(of:", in: Array(source)).isEmpty,
                      "a file count alone would leave a show with only waiting downloads unasked")
        XCTAssertEqual(SourceScanning.indices(of: #".confirmationDialog("Keep Downloads?""#, in: Array(source)).count, 1)
        XCTAssertTrue(source.contains("downloads: .keep") && source.contains("downloads: .delete"))
        XCTAssertTrue(source.contains(#""Unsubscribe from \(unsubscribeName)?""#),
                      "the Mac's existing confirmation stays for a show with no downloads")
    }

    /// The question stays open while a sync can run, and a sync that removes the show deletes its model. A dialog that
    /// holds the `Podcast` and reads its title when it draws can trap on that, so the pending state
    /// carries the title and URL as strings, read when the question was asked, and the buttons look the show up live.
    func test_keepDownloadsDialog_holdsNoModel() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/LibraryView.swift")
        let source = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8), keepStrings: true))
        XCTAssertFalse(source.contains("pendingUnsubscribe: Podcast"), "the pending state is not a model")
        XCTAssertFalse(source.contains(#"downloaded from \(podcast.title)"#), "the message does not read a held model")
        XCTAssertTrue(source.contains(#"downloaded from \(pending.title)"#), "the message reads the captured title")
    }

    func test_removeSubscription_refusesBeforeCascadeDeleteWhenDiscoverySuppressionIsUnavailable() async throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.autosaveEnabled = false
        let feed = "https://unsub-discovery.example.test/feed.xml"
        let podcast = Podcast(url: feed, title: "Pending")
        context.insert(podcast)
        try context.save()
        let manager = PodcastManager(modelContext: context, storeURLProvider: { nil }, storeHealthCheck: { false })
        manager.associateWithCurrentProfile(url: feed)
        manager.loadSubscriptions()
        let owner = try XCTUnwrap(manager.discoveryOwnerKey)
        let seed = SyncStore(container: container)
        var parsed = ParsedPodcast()
        parsed.title = "Pending"
        let rows = (0..<2).map { index -> ParsedEpisode in
            var row = ParsedEpisode()
            row.guid = "unsub-\(index)-\(UUID().uuidString)"
            row.title = row.guid
            row.audioUrl = "https://cdn.example.test/\(row.guid).mp3"
            row.feedItemIndex = index
            return row
        }
        let result = FeedFetchResult(url: feed, authHeader: nil, parsed: parsed, episodes: rows)
        let applied = await seed.applyFeedResults([result], discoveryOwner: owner)
        XCTAssertTrue(applied.persisted)
        let initial = await seed.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(initial.count, 2)
        XCTAssertTrue(initial.allSatisfy { $0.feedURL == feed && $0.ownerKey == owner })

        let removed = await manager.removeSubscription(podcast, downloads: .keep)
        XCTAssertFalse(removed)
        let freshContext = ModelContext(container)
        let remainingFeeds = try freshContext.fetch(FetchDescriptor<Podcast>())
        let remainingEpisodes = try freshContext.fetch(FetchDescriptor<Episode>())
        XCTAssertTrue(remainingFeeds.contains { $0.url == feed },
                      "failed suppression must not disassociate or cascade-delete the subscription")
        XCTAssertEqual(remainingEpisodes.filter { $0.podcastUrl == feed }.count, 2,
                       "all feed episodes remain when any pre-delete suppression boundary refuses")
        let after = await SyncStore(container: container).pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(after, initial, "failed pre-delete suppression retains the whole exact feed batch")
    }
}

// MARK: - Remote removal fixture (shared by the orchestrator and parity tests)

/// A subscribed show with one downloaded episode, beside a second show that stays, on a download manager over a
/// temporary directory and a fake transport: what the remote-removal tests (`GPodderSyncOrchestratorTests`, `ProSyncOrchestratorTests`,
/// `SyncOrchestratorParityTests`) run a server removal against. The classes' own `DownloadManager()` is the real one,
/// over the app's Documents/Downloads. The second show keeps the profile's subscription list from emptying, which
/// `loadSubscriptions()` reads as a lost list and answers by re-adopting every podcast.
@MainActor
struct RemovedShowDownloadFixture {
    /// The policy the show carries, which a Keep must capture on the record.
    static let showPolicy: DownloadCleanupPolicy = .afterOneMonth

    let directory: URL
    let downloads: DownloadManager
    let podcastUrl: String
    /// The show that stays subscribed. Nothing real is behind its host.
    let keptUrl: String
    let guid: String
    let file: URL

    /// Inserts the show and its downloaded episode into `context`, subscribes `manager` to it under the active
    /// profile, and points `manager.downloadManager` at the fixture's manager.
    static func make(context: ModelContext, manager: PodcastManager, tag: String) async throws -> RemovedShowDownloadFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("removed-show-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let downloads = DownloadManager(downloadsDirectory: directory, transport: FakeDownloadTransport())
        try await downloads.waitUntilReady()
        await downloads.waitForSettledOperations()   // launch rehydration has finished

        let podcastUrl = "https://removed-\(tag)-\(UUID().uuidString).example.com/feed"
        let keptUrl = "https://kept-\(tag)-\(UUID().uuidString).invalid/feed"
        let podcast = Podcast(url: podcastUrl, title: "Removed Elsewhere")
        var settings = PodcastSettings()
        settings.downloadCleanupPolicy = showPolicy
        podcast.settings = settings
        context.insert(podcast)
        let guid = "removed-\(tag)-\(UUID().uuidString)"
        context.insert(Episode(guid: guid, title: "Downloaded Here", audioUrl: "\(podcastUrl)/1.mp3", podcast: podcast))
        context.insert(Podcast(url: keptUrl, title: "Stays"))
        try context.save()
        manager.associateWithCurrentProfile(url: podcastUrl)
        manager.associateWithCurrentProfile(url: keptUrl)
        manager.loadSubscriptions()
        manager.downloadManager = downloads

        let file = directory.appendingPathComponent("\(guid).mp3")
        try Data(count: 16 * 1024).write(to: file)
        downloads.downloadedFiles[guid] = file
        return RemovedShowDownloadFixture(directory: directory, downloads: downloads, podcastUrl: podcastUrl,
                                          keptUrl: keptUrl, guid: guid, file: file)
    }

    /// What the show leaving the library must leave behind: the file, and a record that names it and carries the
    /// show's policy, in the mirror and in the records file.
    func assertKept(_ label: String, file callFile: StaticString = #filePath, line: UInt = #line) async throws {
        await downloads.waitForRecordWrites()
        XCTAssertTrue(downloads.isDownloaded(guid), "[\(label)] the download stays", file: callFile, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "[\(label)] the file is still on disk",
                      file: callFile, line: line)
        XCTAssertEqual(downloads.record(for: guid)?.title, "Downloaded Here",
                       "[\(label)] the record names the episode after its row is gone", file: callFile, line: line)
        XCTAssertEqual(downloads.record(for: guid)?.capturedCleanupPolicy, Self.showPolicy,
                       "[\(label)] the record carries the show's policy", file: callFile, line: line)
        let stored = try await downloads.sourceMetadataStore.records()
        XCTAssertEqual(stored[guid]?.capturedCleanupPolicy, Self.showPolicy,
                       "[\(label)] the record reached the records file, not only the mirror", file: callFile, line: line)
    }

    /// Drains the manager's queued writes, then removes the directory.
    func remove() async {
        await downloads.waitForRecordWrites()
        await downloads.waitForSettledOperations()
        try? FileManager.default.removeItem(at: directory)
    }

}

import XCTest
import SwiftData
@testable import YourPods

/// Records for downloads made before records existed.
@MainActor
final class DownloadRecordBackfillTests: DownloadRecordTestCase {

    private static let appSource = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("YourPods/YourPods/YourPodsApp.swift")

    /// Records the GUIDs a seeds call was asked for.
    private actor SeedSpy {
        var asked: [String] = []
        var calls = 0
        func record(_ guids: [String]) { asked = guids.sorted(); calls += 1 }
    }

    private func item(_ guid: String, title: String) -> QueueItem {
        DownloadRecordFixtures.queueItem(guid, title: title, podcastUrl: "https://g.example/feed")
    }

    private func seed(_ guid: String, title: String) -> DownloadRecord {
        DownloadRecordFixtures.record(guid, title: title)
    }

    /// A legacy download on disk: an audio file named for its GUID, large enough for launch repair to adopt it.
    private func seedLegacyDownload(_ fixture: DownloadSourceFixture) throws {
        try fixture.oldBytes.write(to: fixture.directory.appendingPathComponent("\(fixture.guid).mp3"))
    }

    /// A manager whose store counts its record writes, with `guids` listed as downloaded.
    private func readyManager(downloaded guids: [String], probe: DownloadRecordsFileProbe? = nil) async throws
        -> (DownloadManager, DownloadSourceFixture) {
        let fixture = try makeFixture()
        let store = probe.map { DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: $0) }
        let manager = makeManager(in: fixture, store: store)
        try await manager.waitUntilReady()
        for guid in guids {
            manager.downloadedFiles[guid] = fixture.directory.appendingPathComponent("\(guid).mp3")
        }
        return (manager, fixture)
    }

    func test_backfill_namesFromQueueThenSeeds_andLeavesTheRestUnknown() async throws {
        let probe = DownloadRecordsFileProbe()
        let (manager, fixture) = try await readyManager(downloaded: ["queued", "stored", "nobody", "known"], probe: probe)
        manager.setRecord(seed("known", title: "Already"))
        await manager.waitForRecordWrites()
        let writesBefore = await probe.writes.count
        let spy = SeedSpy()

        await manager.backfillRecords(queueItems: [item("queued", title: "From Queue"), item("known", title: "Ignored")],
                                      seeds: { guids in
            await spy.record(guids)
            return ["stored": DownloadRecordFixtures.record("stored", title: "From Store")]
        })

        XCTAssertEqual(manager.record(for: "queued")?.title, "From Queue")
        XCTAssertEqual(manager.record(for: "stored")?.title, "From Store")
        XCTAssertNil(manager.record(for: "nobody"), "a download nothing can name stays unknown")
        XCTAssertEqual(manager.record(for: "known")?.title, "Already", "an existing record is never overwritten")
        let asked = await spy.asked
        XCTAssertEqual(asked, ["nobody", "stored"], "the store is asked only for what the queue couldn't name")

        await manager.waitForRecordWrites()
        let onDisk = try await DownloadRecordFixtures.onDisk(in: fixture.directory)
        XCTAssertEqual(Set(onDisk.keys), ["known", "queued", "stored"])
        let writesAfter = await probe.writes.count
        XCTAssertEqual(writesAfter - writesBefore, 1, "all the backfilled records go to the store in one call")
    }

    func test_backfill_withNothingMissing_neverAsksTheStore() async throws {
        let (manager, _) = try await readyManager(downloaded: ["known"])
        manager.setRecord(seed("known", title: "Already"))
        let spy = SeedSpy()

        await manager.backfillRecords(queueItems: [], seeds: { guids in await spy.record(guids); return [:] })

        let calls = await spy.calls
        XCTAssertEqual(calls, 0)
    }

    /// Delete Unknown Files reads this: until the backfill has run, a download that has an episode
    /// but no record yet looks unknown, and deleting "unknown" files would delete real downloads. Ready is not
    /// enough, and a backfill that finds nothing to do still counts as run.
    func test_recordsBackfilled_isFalseUntilTheBackfillHasRun() async throws {
        let scenarios: [(why: String, downloaded: [String], queue: [String])] = [
            ("nothing downloaded", [], []),
            ("a download no source can name", ["unnamed"], []),
            ("a download the queue names", ["queued"], ["queued"]),
        ]
        for scenario in scenarios {
            let (manager, _) = try await readyManager(downloaded: scenario.downloaded)
            XCTAssertFalse(manager.recordsBackfilled, "\(scenario.why): ready is not backfilled")
            await manager.backfillRecords(queueItems: scenario.queue.map { item($0, title: $0) }, seeds: { _ in [:] })
            XCTAssertTrue(manager.recordsBackfilled, "\(scenario.why): the backfill ran")
        }
    }

    func test_backfill_waitsForReadiness_thenNamesWhatLaunchRepairFound() async throws {
        let fixture = try makeFixture()
        try seedLegacyDownload(fixture)   // launch repair adopts it; the manager learns of it only once repair has run
        let manager = makeManager(in: fixture)

        await manager.backfillRecords(queueItems: [item(fixture.guid, title: "Found after repair")], seeds: { _ in [:] })

        XCTAssertEqual(manager.record(for: fixture.guid)?.title, "Found after repair",
                       "called before readiness, it must wait, not look at an empty downloadedFiles")
    }

    func test_backfill_skipsADownloadDeletedWhileTheSeedsWereLoading() async throws {
        let (manager, _) = try await readyManager(downloaded: ["gone", "kept"])

        await manager.backfillRecords(queueItems: [], seeds: { _ in
            await MainActor.run { _ = manager.downloadedFiles.removeValue(forKey: "gone") }
            return ["gone": DownloadRecordFixtures.record("gone", title: "Stale"),
                    "kept": DownloadRecordFixtures.record("kept", title: "Kept")]
        })

        XCTAssertNil(manager.record(for: "gone"), "a record for a download that no longer exists would be a ghost row")
        XCTAssertEqual(manager.record(for: "kept")?.title, "Kept")
    }

    func test_backfill_neverOverwritesARecordSetWhileTheSeedsWereLoading() async throws {
        let (manager, _) = try await readyManager(downloaded: ["raced"])

        await manager.backfillRecords(queueItems: [], seeds: { _ in
            await MainActor.run { manager.setRecord(DownloadRecordFixtures.record("raced", title: "Winner")) }
            return ["raced": DownloadRecordFixtures.record("raced", title: "Loser")]
        })

        XCTAssertEqual(manager.record(for: "raced")?.title, "Winner")
    }

    // MARK: - SyncStore seeds

    func test_syncStoreSeeds_findEpisodeRowsOfAnyPodcast_andSkipRowsWithNoAudio() async throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcast = Podcast(url: "https://h.example/feed", title: "Left Behind")
        container.mainContext.insert(podcast)
        container.mainContext.insert(Episode(guid: "h1", title: "H1", episodeDescription: nil,
                                             audioUrl: "https://h.example/1.mp3", pubDate: nil, imageUrl: nil,
                                             durationSeconds: nil, podcast: podcast))
        container.mainContext.insert(Episode(guid: "h2", title: "H2 no audio", episodeDescription: nil,
                                             audioUrl: nil, pubDate: nil, imageUrl: nil,
                                             durationSeconds: nil, podcast: podcast))
        container.mainContext.insert(Episode(guid: "orphan", title: "Orphan", episodeDescription: nil,
                                             audioUrl: "https://h.example/o.mp3", pubDate: nil, imageUrl: nil,
                                             durationSeconds: nil, podcast: nil))
        try container.mainContext.save()
        let store = SyncStore(container: container)

        let seeds = await store.downloadRecordSeeds(forGuids: ["h1", "h2", "orphan", "absent"])

        XCTAssertEqual(seeds["h1"]?.title, "H1")
        XCTAssertEqual(seeds["h1"]?.podcastTitle, "Left Behind")
        XCTAssertEqual(seeds["h1"]?.podcastUrl, "https://h.example/feed")
        XCTAssertNil(seeds["h2"], "a row with no audio URL cannot name a download")
        XCTAssertEqual(seeds["orphan"]?.title, "Orphan", "a row with no podcast still names the episode")
        XCTAssertEqual(seeds["orphan"]?.podcastTitle, "")
        XCTAssertNil(seeds["absent"])
        let none = await store.downloadRecordSeeds(forGuids: [])
        XCTAssertEqual(none, [:])
    }

    // MARK: - Startup wiring

    /// The backfill runs once per process, after the claim, only after the manager is ready, and never in a Mac test host
    /// (`attachesSyncProfile` is false there: the host is the developer's real app).
    func test_startupTask_registersTheBackfillAfterTheClaim_behindTheTestHostGate() throws {
        let source = try String(contentsOf: Self.appSource, encoding: .utf8)
        let claim = try XCTUnwrap(source.range(of: "guard LaunchOnce.startup.claim() else {"))
        let call = try XCTUnwrap(source.range(of: "backfillRecords(queueItems:"))
        XCTAssertEqual(source.components(separatedBy: "backfillRecords(").count - 1, 1, "one call site")
        XCTAssertLessThan(claim.lowerBound, call.lowerBound, "the backfill belongs to the once-per-process startup")

        let gate = try XCTUnwrap(source.range(of: "if attachesSyncProfile {", options: .backwards,
                                              range: claim.upperBound..<call.lowerBound),
                                 "the backfill must sit behind the test-host gate")
        let inside = source[gate.lowerBound..<call.lowerBound]
        XCTAssertGreaterThan(inside.filter { $0 == "{" }.count, inside.filter { $0 == "}" }.count,
                             "the call must still be inside the gate's braces")
        XCTAssertTrue(inside.contains("downloadManager.whenReady"), "register on readiness, not before it")
    }
}

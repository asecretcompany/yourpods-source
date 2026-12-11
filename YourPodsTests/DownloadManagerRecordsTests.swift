import XCTest
@testable import YourPods

/// `DownloadManager`'s records, in temporary directories.
@MainActor
final class DownloadManagerRecordsTests: DownloadRecordTestCase {

    private func record(_ guid: String, title: String = "T") -> DownloadRecord {
        DownloadRecordFixtures.record(guid, title: title)
    }

    /// Records already on disk before a manager exists, as a previous launch left them.
    private func seedDisk(_ fixture: DownloadSourceFixture, _ records: [DownloadRecord]) throws {
        try DownloadRecordFixtures.writeRecordsFile(records, in: fixture.directory)
    }

    // MARK: - Persistence

    func test_setRecord_persistsAcrossManagers() async throws {
        let fixture = try makeFixture()
        let first = makeManager(in: fixture)
        try await first.waitUntilReady()

        first.setRecord(record("g1", title: "Saved"))
        XCTAssertEqual(first.record(for: "g1")?.title, "Saved", "the mirror changes at once")
        await first.waitForRecordWrites()

        let second = makeManager(in: fixture)
        try await second.waitUntilReady()
        XCTAssertEqual(second.record(for: "g1")?.title, "Saved")
    }

    func test_recordsSetBeforeReady_winOverTheCopiesOnDisk() async throws {
        let fixture = try makeFixture()
        try seedDisk(fixture, [record("g1", title: "Disk"), record("diskOnly", title: "Disk only")])
        let manager = makeManager(in: fixture)

        // Before the first suspension: initialization has not run yet.
        manager.setRecord(record("g1", title: "Pending"))
        try await manager.waitUntilReady()

        XCTAssertEqual(manager.record(for: "g1")?.title, "Pending")
        XCTAssertEqual(manager.record(for: "diskOnly")?.title, "Disk only", "the rest of the disk copy still loads")
        await manager.waitForRecordWrites()
        let second = makeManager(in: fixture)
        try await second.waitUntilReady()
        XCTAssertEqual(second.record(for: "g1")?.title, "Pending", "the pending write reached the file")
    }

    func test_removeRecordBeforeReady_isNotBroughtBackByTheDiskCopy() async throws {
        let fixture = try makeFixture()
        try seedDisk(fixture, [record("gone"), record("diskOnly", title: "Disk only")])
        let manager = makeManager(in: fixture)

        manager.removeRecord(guid: "gone")   // before the first suspension
        try await manager.waitUntilReady()

        XCTAssertEqual(manager.record(for: "diskOnly")?.title, "Disk only", "the disk copy loaded")
        XCTAssertNil(manager.record(for: "gone"), "the load must not resurrect a record removed before readiness")
        await manager.waitForRecordWrites()
        let onDisk = try await DownloadRecordFixtures.onDisk(in: fixture.directory)
        XCTAssertEqual(Set(onDisk.keys), ["diskOnly"])
    }

    func test_unreadableRecordsFile_doesNotFailLaunch_andLeavesAnEmptyMirror() async throws {
        let fixture = try makeFixture()
        // A directory where the file belongs: reading it throws something other than "no such file".
        let recordsFile = fixture.directory.appendingPathComponent(DownloadRecordFixtures.recordsFilename)
        try FileManager.default.createDirectory(at: recordsFile, withIntermediateDirectories: true)
        do {
            _ = try await DownloadSourceMetadataStore(directory: fixture.directory).records()
            XCTFail("precondition: reading the records file must throw, or this test proves nothing")
        } catch {}
        let manager = makeManager(in: fixture)

        try await manager.waitUntilReady()

        XCTAssertTrue(manager.isReady, "a records read that throws must not fail launch")
        XCTAssertNil(manager.initializationFailure)
        XCTAssertEqual(manager.records, [:])
    }

    func test_recordWrites_landInTheOrderTheyWereMade() async throws {
        let fixture = try makeFixture()
        let manager = makeManager(in: fixture)
        try await manager.waitUntilReady()

        manager.setRecord(record("g", title: "A"))
        manager.removeRecord(guid: "g")
        manager.setRecord(record("g", title: "B"))
        manager.setRecord(record("h"))
        manager.removeRecord(guid: "h")
        await manager.waitForRecordWrites()

        let onDisk = try await DownloadRecordFixtures.onDisk(in: fixture.directory)
        XCTAssertEqual(onDisk["g"]?.title, "B")
        XCTAssertNil(onDisk["h"])
        XCTAssertEqual(manager.record(for: "g")?.title, "B")
        XCTAssertNil(manager.record(for: "h"))
    }

    /// A hot-path fix. The hook names the episode a source mutation concerns, so the player can withdraw only
    /// that episode's local path. A cancel and a delete both tear a transfer down and the delete also queues a
    /// mutation: every call in the sequence carries the GUID of the episode it concerns, never another's.
    func test_sourceMutationHook_namesTheEpisodeEachMutationConcerns() async throws {
        let fixture = try makeFixture()
        let manager = makeManager(in: fixture)
        try await manager.waitUntilReady()
        var calls: [String?] = []
        manager.onSourceMutationWillBegin = { calls.append($0) }

        manager.cancelDownload(guid: "ep-a")
        XCTAssertEqual(calls, ["ep-a"], "cancel concerns exactly its own episode")

        calls = []
        manager.deleteDownload(guid: "ep-b")
        try await manager.waitForSettledSources()
        XCTAssertFalse(calls.isEmpty, "a delete begins a source mutation")
        XCTAssertTrue(calls.allSatisfy { $0 == "ep-b" }, "every notification names the deleted episode: \(calls)")
    }

    func test_recordWrites_areNotSourceMutations() async throws {
        let fixture = try makeFixture()
        let manager = makeManager(in: fixture)
        try await manager.waitUntilReady()
        var willBegin = 0
        var didSettle = 0
        manager.onSourceMutationWillBegin = { _ in willBegin += 1 }
        manager.onSourceMutationDidSettle = { didSettle += 1 }
        let revision = manager.settledSourceRevision

        manager.setRecord(record("a"))
        manager.setRecords([record("b"), record("c")])
        manager.removeRecord(guid: "b")
        XCTAssertTrue(manager.sourcesAreSettled, "a queued record write is not an unsettled source")
        await manager.waitForRecordWrites()

        let onDisk = try await DownloadRecordFixtures.onDisk(in: fixture.directory)
        XCTAssertEqual(Set(onDisk.keys), ["a", "c"], "the writes happened")
        XCTAssertEqual(willBegin, 0, "Mac transcript tooling reads these signals; records must not add windows")
        XCTAssertEqual(didSettle, 0)
        XCTAssertEqual(manager.settledSourceRevision, revision)
        XCTAssertTrue(manager.sourcesAreSettled)
    }

    // MARK: - Deleting a download

    func test_deleteDownload_removesTheRecord_andLeavesOtherRecordsAlone() async throws {
        let fixture = try makeFixture()
        try fixture.seed()
        let manager = makeManager(in: fixture)
        try await manager.waitUntilReady()
        manager.setRecords([record(fixture.guid), record("inFlight"), record("other")])
        await manager.waitForRecordWrites()

        manager.deleteDownload(guid: fixture.guid)
        await manager.waitForSettledOperations()
        await manager.waitForRecordWrites()

        XCTAssertNil(manager.record(for: fixture.guid))
        XCTAssertNotNil(manager.record(for: "inFlight"))
        XCTAssertNotNil(manager.record(for: "other"))
        XCTAssertNil(manager.mutationFailures[fixture.guid])
        let onDisk = try await DownloadRecordFixtures.onDisk(in: fixture.directory)
        XCTAssertEqual(Set(onDisk.keys), ["inFlight", "other"])
        XCTAssertNil(try fixture.manifest()[fixture.guid])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.audio.path))
    }

    func test_deleteDownload_ofAGuidWithNoFile_keepsItsRecord() async throws {
        let fixture = try makeFixture()
        let manager = makeManager(in: fixture)
        try await manager.waitUntilReady()
        manager.setRecord(record("inFlight"))
        await manager.waitForRecordWrites()

        manager.deleteDownload(guid: "inFlight")
        await manager.waitForSettledOperations()
        await manager.waitForRecordWrites()

        XCTAssertNotNil(manager.record(for: "inFlight"),
                        "deleteDownload only removes what was on disk; cancelling an in-flight download is cancelDownload's job")
        let onDisk = try await DownloadRecordFixtures.onDisk(in: fixture.directory)
        XCTAssertNotNil(onDisk["inFlight"])
    }

    func test_deleteDownload_waitsForQueuedRecordWrites_soTheyCannotBringTheRecordBack() async throws {
        let fixture = try makeFixture()
        try fixture.seed()
        let held = expectation(description: "the first record write is held at the file")
        let probe = DownloadRecordsFileProbe(holdBeforeWriting: DownloadRecordFixtures.recordsFilename,
                                             onHeld: { held.fulfill() })
        let manager = makeManager(in: fixture, store: DownloadSourceMetadataStore(
            directory: fixture.directory, fileAccess: probe))
        try await manager.waitUntilReady()

        manager.setRecord(record("other"))                  // write 1: owns the maps lease, held before the file
        await fulfillment(of: [held], timeout: 2)
        manager.setRecord(record(fixture.guid))             // write 2: queued behind write 1
        manager.deleteDownload(guid: fixture.guid)          // must run after write 2, not between the two
        for _ in 0..<50 { await Task.yield() }
        await probe.release()
        await manager.waitForRecordWrites()
        await manager.waitForSettledOperations()

        let onDisk = try await DownloadRecordFixtures.onDisk(in: fixture.directory)
        XCTAssertNil(onDisk[fixture.guid], "a write queued before the delete must not land after it")
        XCTAssertNotNil(onDisk["other"])
        XCTAssertNil(manager.record(for: fixture.guid))
    }

    // MARK: - Requests

    /// A request whose transfer waits on `gate`, then fails. The authorization header sends it down the protected-feed
    /// path, whose downloader is injectable.
    private func request(_ guid: String, title: String, podcastUrl: String = "https://e.example/feed",
                         audioUrl: String? = nil) -> DownloadRequest {
        var item = DownloadRecordFixtures.queueItem(guid, title: title, podcastUrl: podcastUrl, audioUrl: audioUrl)
        item.authHeaders = ["Authorization": "fixture"]
        return DownloadRequest(queueItem: item)
    }

    func test_download_writesTheRecordBeforeTheTransferStarts() async throws {
        let fixture = try makeFixture()
        let manager = makeManager(in: fixture)
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()   // a request is decided once launch rehydration has finished
        let gate = DownloadTestGate()
        manager.protectedDownloader = { _ in await gate.wait(); throw URLError(.cancelled) }

        manager.download(request("r1", title: "Recorded"))

        XCTAssertEqual(manager.record(for: "r1")?.title, "Recorded", "the row has its title at once")
        XCTAssertNotNil(manager.activeDownloads["r1"])
        await manager.waitForRecordWrites()
        let second = makeManager(in: fixture)
        try await second.waitUntilReady()
        XCTAssertEqual(second.record(for: "r1")?.title, "Recorded",
                       "the record is on disk, so a relaunch mid-download can still name it")
        await gate.open()
    }

    func test_download_ofADownloadAlreadyInFlight_leavesItsRecordAlone() async throws {
        let fixture = try makeFixture()
        let manager = makeManager(in: fixture)
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()   // a request is decided once launch rehydration has finished
        let gate = DownloadTestGate()
        manager.protectedDownloader = { _ in await gate.wait(); throw URLError(.cancelled) }

        manager.download(request("r2", title: "First"))
        manager.download(request("r2", title: "Second"))

        XCTAssertEqual(manager.record(for: "r2")?.title, "First", "startDownload refuses the second, so it must not rewrite")
        await gate.open()
    }

    func test_download_ofAFailedDownload_keepsWhatTheRecordKnows_andClearsTheFailure() async throws {
        let fixture = try makeFixture()
        let manager = makeManager(in: fixture)
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()   // a request is decided once launch rehydration has finished
        let gate = DownloadTestGate()
        manager.protectedDownloader = { _ in await gate.wait(); throw URLError(.cancelled) }
        var earlier = record("r3", title: "Old title")
        earlier.capturedCleanupPolicy = .never
        earlier.failure = .timedOut
        earlier.isPaused = true
        manager.setRecord(earlier)
        manager.activeDownloads["r3"] = DownloadTask(guid: "r3", url: earlier.audioUrl, progress: 0, status: .failed)

        manager.download(request("r3", title: "New title", podcastUrl: ""))

        let merged = try XCTUnwrap(manager.record(for: "r3"))
        XCTAssertEqual(merged.title, "New title")
        XCTAssertEqual(merged.podcastUrl, "https://e.example/feed", "an empty feed URL never wipes a known one")
        XCTAssertEqual(merged.createdAt, DownloadRecordFixtures.created, "the first request's date stays")
        XCTAssertEqual(merged.capturedCleanupPolicy, .never)
        XCTAssertNil(merged.failure)
        XCTAssertFalse(merged.isPaused)
        await gate.open()
    }

    func test_redownload_writesTheRecord_butIsRefusedWithoutAFeedURL() async throws {
        let fixture = try makeFixture()
        try fixture.seed()
        let manager = makeManager(in: fixture)
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()   // a request is decided once launch rehydration has finished
        XCTAssertTrue(manager.isDownloaded(fixture.guid), "precondition: a finished download to replace")
        let gate = DownloadTestGate()
        manager.protectedDownloader = { _ in await gate.wait(); throw URLError(.cancelled) }

        manager.redownload(request(fixture.guid, title: "No feed", podcastUrl: "", audioUrl: fixture.audioURL))
        XCTAssertNil(manager.record(for: fixture.guid), "a refused replacement writes nothing")
        XCTAssertNil(manager.activeDownloads[fixture.guid])

        manager.redownload(request(fixture.guid, title: "Replacement", podcastUrl: fixture.feed, audioUrl: fixture.audioURL))
        XCTAssertEqual(manager.record(for: fixture.guid)?.title, "Replacement")
        XCTAssertNotNil(manager.activeDownloads[fixture.guid], "the replacement started although the file is on disk")
        await gate.open()
    }
}

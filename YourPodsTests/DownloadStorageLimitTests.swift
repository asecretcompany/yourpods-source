import XCTest
import SwiftData
import os
@testable import YourPods

/// Enforcing the storage limit.
@MainActor
final class DownloadStorageLimitTests: XCTestCase {

    @MainActor private final class ContextCounter { var count = 0 }

    private var tempDir: URL!
    private var managers: [DownloadManager] = []
    private var container: ModelContainer!
    private var defaultsSuite: String!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-limit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defaultsSuite = "dm-limit-\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        for manager in managers {   // drain before the directory goes
            await manager.waitForRecordWrites()
            await manager.waitForSettledOperations()
        }
        managers = []
        container = nil
        try? FileManager.default.removeItem(at: tempDir)
        UserDefaults().removePersistentDomain(forName: defaultsSuite)
        try await super.tearDown()
    }

    private func makeManager(transport: FakeDownloadTransport = FakeDownloadTransport()) async throws -> DownloadManager {
        let manager = DownloadManager(downloadsDirectory: tempDir, transport: transport)
        managers.append(manager)
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()   // a request is decided once launch rehydration has finished
        return manager
    }

    private func onDisk(_ dm: DownloadManager, _ guid: String, kb: Int) throws {
        let url = tempDir.appendingPathComponent("\(guid).mp3")
        try Data(count: kb * 1024).write(to: url)
        dm.downloadedFiles[guid] = url
    }

    private func fileExists(_ guid: String) -> Bool {
        FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("\(guid).mp3").path)
    }

    private func request(_ guid: String) -> DownloadRequest {
        DownloadRequest(queueItem: QueueItem(id: guid, title: guid, podcastTitle: "P",
                                             audioUrl: "https://m.example/\(guid).mp3", artworkUrl: nil,
                                             durationSeconds: nil, podcastUrl: "", pubDate: nil))
    }

    /// Requests `guid` and delivers a finished 16 KB transfer for it, as the background session would.
    private func finishDownload(_ guid: String, on dm: DownloadManager, transport: FakeDownloadTransport,
                                beforeFinishing: (() -> Void)? = nil) async throws {
        dm.download(request(guid))
        await dm.waitForSettledOperations()
        let started = try transport.lastStart(of: guid)
        beforeFinishing?()
        dm.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                              location: try DownloadTestFiles.episodeFile(bytes: 16 * 1024),
                              responseStatus: 200, requestURL: started.url)
        await dm.waitForSettledOperations()
    }

    /// `inner`, counting how often the limit asks for its inputs. Past `bailAfter` asks it answers nil, which ends
    /// any chain of re-plans: a runaway shows as a count assertion failing, never as a test that hangs.
    private func counting(_ inner: @escaping @MainActor ([String]) -> DownloadStorageContext?, _ asked: ContextCounter,
                          bailAfter: Int = 10) -> @MainActor ([String]) -> DownloadStorageContext? {
        { guids in
            asked.count += 1
            return asked.count > bailAfter ? nil : inner(guids)
        }
    }

    /// A download whose file sits outside the downloads directory: its delete throws (`unsafePath`) before touching
    /// anything, which is a deterministic failed delete.
    private func undeletable(_ dm: DownloadManager, _ guid: String, kb: Int) throws {
        let outside = tempDir.deletingLastPathComponent()
            .appendingPathComponent("dm-limit-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: outside) }
        let url = outside.appendingPathComponent("\(guid).mp3")
        try Data(count: kb * 1024).write(to: url)
        dm.downloadedFiles[guid] = url
    }

    /// Yields until `condition` holds, for work that finishes on other executors. Bounded, never a sleep.
    private func pollUntil(_ condition: () -> Bool) async {
        var spins = 0
        while !condition(), spins < 5_000_000 { spins += 1; await Task.yield() }
    }

    private func context(limit: Int64) -> @MainActor ([String]) -> DownloadStorageContext? {
        { guids in
            DownloadStorageContext(limitBytes: limit, queuedGuids: [], playingGuid: nil,
                                   facts: Dictionary(uniqueKeysWithValues: guids.map {
                                       ($0, DownloadStorageFact(policy: .afterOneWeek, libraryPlayed: false)) }))
        }
    }

    // MARK: - Enforcing

    func test_storageEnforcementWaitsForRestoredEpisodeAndClipProtection() async throws {
        try await exerciseBootstrapProtection(failed: false)
    }

    func test_storageEnforcementPreservesDownloadsWhenQueueRestoreFails() async throws {
        try await exerciseBootstrapProtection(failed: true)
    }

    private func exerciseBootstrapProtection(failed: Bool) async throws {
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        func item(_ id: String) -> QueueItem {
            QueueItem(id: id, title: id, podcastTitle: "Storage", audioUrl: "https://m.example/\(id).mp3",
                      artworkUrl: nil, durationSeconds: 600, podcastUrl: "https://m.example/feed", pubDate: nil)
        }
        let clip = try XCTUnwrap(QueueClip(id: "ultra-moment:storage-clip", title: "Saved clip", startSec: 10, endSec: 70,
                                         parts: nil, episodeGuid: "clip-source"))
        let clipSource = UltraRunSource(episodeGuid: "clip-source", podcastUrl: "https://m.example/feed",
            audioUrl: "https://m.example/clip-source.mp3", episodeTitle: "Source", podcastTitle: "Storage",
            artworkUrl: nil, durationSeconds: 600)
        let snapshot = QueueSnapshot(revision: 1, queue: [item("queued"), QueueItem.clipRow(clip, source: clipSource)],
            currentItem: item("current"), position: 120, playbackEventTime: .distantPast, heardSinceStart: 0, leftByNext: [])
        let corrupt = Data("unreadable authoritative queue".utf8)
        if failed { try corrupt.write(to: fixture.fileURL) }
        else { _ = try await QueueSnapshotStore(fileURL: fixture.fileURL).write(snapshot) }
        let gate = SnapshotTestGate()
        let audio = AudioManager(queueDefaults: fixture.defaults,
            queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL,
                beforeLoad: { if !failed { await gate.park() } }))
        let player = PlayerManager(audioManager: audio)
        let transport = FakeDownloadTransport()
        let dm = try await makeManager(transport: transport)
        player.downloadManager = dm
        for (offset, guid) in ["current", "queued", "clip-source", "obsolete"].enumerated() {
            try onDisk(dm, guid, kb: 20)
            dm.playedDates[guid] = Date(timeIntervalSince1970: TimeInterval(offset + 1))
        }
        dm.storageContext = { guids in
            player.downloadStorageContext(limitBytes: 10 * 1024,
                facts: Dictionary(uniqueKeysWithValues: guids.map {
                    ($0, DownloadStorageFact(policy: .oncePlayed, libraryPlayed: $0 != "new-download"))
                }))
        }
        if failed {
            do { try await audio.awaitQueueRestoration(); XCTFail("corrupt fixture must fail") } catch { }
        } else {
            let deadline = ContinuousClock.now + .seconds(5)
            while !(await gate.entered), ContinuousClock.now < deadline { await Task.yield() }
            let entered = await gate.entered
            XCTAssertTrue(entered)
            guard entered else { await gate.release(); return }
        }
        // Completion remains independent of queue restoration, even though its storage sweep must defer.
        try await finishDownload("new-download", on: dm, transport: transport)
        XCTAssertTrue(dm.isDownloaded("new-download"), "queue readiness must not block durable download finalization")
        dm.enforceStorageLimit()
        await dm.waitForSettledOperations()
        for guid in ["current", "queued", "clip-source", "obsolete"] {
            XCTAssertTrue(dm.isDownloaded(guid), "unavailable protection cannot authorize deleting \(guid)")
            XCTAssertTrue(fileExists(guid), "the actual offline bytes must survive")
        }
        if failed {
            XCTAssertEqual(try Data(contentsOf: fixture.fileURL), corrupt)
        } else {
            await gate.release()
            try await audio.awaitQueueRestoration()
            // Positive control for the retry wired by the app's successful-bootstrap task.
            dm.enforceStorageLimit()
            await dm.waitForSettledOperations()
            for guid in ["current", "queued", "clip-source"] {
                XCTAssertTrue(dm.isDownloaded(guid), "restored playback protects \(guid)")
                XCTAssertTrue(fileExists(guid))
            }
            XCTAssertFalse(dm.isDownloaded("obsolete"), "a ready context still enforces the storage limit")
            XCTAssertFalse(fileExists("obsolete"))
            XCTAssertTrue(dm.isDownloaded("new-download"), "the newly completed unplayed file remains playable")
            XCTAssertTrue(dm.autoDownloadsPausedForStorage, "protected content over the limit pauses new automatic downloads")
        }
    }

    func test_appRetriesStorageEnforcementAfterSuccessfulQueueBootstrapInsideHostWriterGate() throws {
        let source = try maskedSource("YourPods/YourPods/YourPodsApp.swift")
        let ready = try body(of: "audio.whenQueueReady { [weak audio, weak podcast, weak download] in", in: source)
        let guardIndex = try XCTUnwrap(ready.range(of: "launchPersistence.allowsLaunchWriters else { return }"))
        let retry = try XCTUnwrap(ready.range(of: "download.whenReady { $0.enforceStorageLimit() }"),
                                 "the shared successful bootstrap must re-evaluate deferred storage cleanup")
        XCTAssertGreaterThan(retry.lowerBound, guardIndex.upperBound, "the native test host must not register eviction")
    }


    func test_enforce_deletesPlayed_andFlagsWhenItCantMakeRoom() async throws {
        let dm = try await makeManager()
        try onDisk(dm, "played", kb: 20)
        try onDisk(dm, "unplayed", kb: 20)
        dm.playedDates["played"] = Date(timeIntervalSince1970: 1)
        dm.storageContext = context(limit: 10 * 1024)

        dm.enforceStorageLimit()
        await dm.waitForSettledOperations()   // eviction is a store transaction, like any delete

        XCTAssertFalse(dm.isDownloaded("played"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("played.mp3").path))
        XCTAssertNil(dm.playedDates["played"], "deleteDownload clears the played date once the transaction settles")
        XCTAssertTrue(dm.isDownloaded("unplayed"))
        XCTAssertTrue(dm.autoDownloadsPausedForStorage)
    }

    func test_enforce_withTheLimitOff_doesNothing() async throws {
        let dm = try await makeManager()
        try onDisk(dm, "x", kb: 20)
        dm.playedDates["x"] = Date()
        dm.storageContext = { _ in DownloadStorageContext(limitBytes: 0, queuedGuids: [], playingGuid: nil, facts: [:]) }

        dm.enforceStorageLimit()
        await dm.waitForSettledOperations()

        XCTAssertTrue(dm.isDownloaded("x"))
        XCTAssertFalse(dm.autoDownloadsPausedForStorage)
    }

    func test_enforce_beforeTheManagerIsReady_doesNothing() async throws {
        // Built here, not by makeManager(): nothing may suspend between the init and the assertions, or startup
        // repair gets to run and the manager is ready.
        let dm = DownloadManager(downloadsDirectory: tempDir, transport: FakeDownloadTransport())
        managers.append(dm)
        // Startup repair has not finished, so downloadedFiles is not the whole picture.
        XCTAssertFalse(dm.isReady)
        try onDisk(dm, "early", kb: 20)
        dm.playedDates["early"] = Date(timeIntervalSince1970: 1)
        let asked = ContextCounter()
        let inner = context(limit: 1024)
        dm.storageContext = { guids in asked.count += 1; return inner(guids) }

        dm.enforceStorageLimit()

        XCTAssertEqual(asked.count, 0, "before readiness the limit doesn't even ask for its inputs")
        XCTAssertTrue(dm.isDownloaded("early"), "nothing is evicted, and nothing is flagged, before readiness")
        XCTAssertFalse(dm.autoDownloadsPausedForStorage)
        // A delete is an async transaction, so the assertions above would also pass for an eviction that was
        // merely queued: once the manager is ready and settled, the download must still be there.
        try await dm.waitUntilReady()
        await dm.waitForSettledOperations()
        XCTAssertTrue(dm.isDownloaded("early"), "an eviction queued before readiness would have landed by now")
        XCTAssertTrue(fileExists("early"))
    }

    /// Every one of these is 20 KB against a 10 KB limit, so only the rules keep them. The context's `libraryUnplayed`
    /// is the library saying "unplayed" about an episode that still has a played date from before the user reopened it.
    func test_enforce_neverEvictsUnplayedQueuedPlayingNeverPolicyOrReopened_butEvictsThePlayedOne() async throws {
        let dm = try await makeManager()
        let protected = ["unplayed", "queued", "playing", "never", "reopened"]
        for guid in protected + ["evictable"] { try onDisk(dm, guid, kb: 20) }
        for guid in ["queued", "playing", "never", "reopened", "evictable"] {
            dm.playedDates[guid] = Date(timeIntervalSince1970: 1)
        }
        dm.storageContext = { guids in
            DownloadStorageContext(
                limitBytes: 10 * 1024, queuedGuids: ["queued"], playingGuid: "playing",
                facts: Dictionary(uniqueKeysWithValues: guids.map { guid in
                    (guid, DownloadStorageFact(policy: guid == "never" ? .never : .afterOneWeek,
                                               libraryPlayed: false, libraryUnplayed: guid == "reopened"))
                }))
        }

        dm.enforceStorageLimit()
        await dm.waitForSettledOperations()

        XCTAssertFalse(dm.isDownloaded("evictable"), "precondition: the one played, free download is evicted")
        for guid in protected {
            XCTAssertTrue(dm.isDownloaded(guid), "\(guid) must survive the limit")
            XCTAssertTrue(fileExists(guid), "\(guid)'s file must survive the limit")
        }
        XCTAssertTrue(dm.autoDownloadsPausedForStorage, "the limit still can't be met")
    }

    func test_enforce_treatsALibraryPlayedEpisodeWithNoRecordedDate_asPlayed() async throws {
        let dm = try await makeManager()
        try onDisk(dm, "synced", kb: 20)     // played on another device: no DownloadManager played date
        try onDisk(dm, "unplayed", kb: 20)
        dm.storageContext = { guids in
            DownloadStorageContext(limitBytes: 30 * 1024, queuedGuids: [], playingGuid: nil,
                                   facts: Dictionary(uniqueKeysWithValues: guids.map {
                                       ($0, DownloadStorageFact(policy: .afterOneWeek, libraryPlayed: $0 == "synced")) }))
        }

        dm.enforceStorageLimit()
        await dm.waitForSettledOperations()

        XCTAssertFalse(dm.isDownloaded("synced"))
        XCTAssertTrue(dm.isDownloaded("unplayed"))
        XCTAssertFalse(dm.autoDownloadsPausedForStorage, "evicting the played one makes room")
    }

    func test_enforce_pausesAndResumes_asTheLimitMoves() async throws {
        let dm = try await makeManager()
        try onDisk(dm, "unplayed", kb: 20)
        let steps: [(limit: Int64, paused: Bool)] = [(10 * 1024, true), (0, false), (10 * 1024, true), (1_000_000, false)]

        for step in steps {
            dm.storageContext = context(limit: step.limit)
            dm.enforceStorageLimit()
            XCTAssertEqual(dm.autoDownloadsPausedForStorage, step.paused, "limit \(step.limit)")
        }
        await dm.waitForSettledOperations()
        XCTAssertTrue(dm.isDownloaded("unplayed"), "an unplayed download is never evicted, however the limit moves")
    }

    func test_enforce_afterADownloadCompletes_makesRoomForIt() async throws {
        let transport = FakeDownloadTransport()
        let dm = try await makeManager(transport: transport)
        try onDisk(dm, "old", kb: 20)
        dm.playedDates["old"] = Date(timeIntervalSince1970: 1)
        dm.storageContext = context(limit: 30 * 1024)   // 20 KB old + 16 KB new is over it

        try await finishDownload("new", on: dm, transport: transport)

        XCTAssertTrue(dm.isDownloaded("new"))
        XCTAssertFalse(dm.isDownloaded("old"), "finishing a download runs the limit")
        XCTAssertFalse(dm.autoDownloadsPausedForStorage)
    }

    /// The only evictable download is the one that just landed: a played episode the user fetched by hand while the
    /// limit is already full of downloads that may not be touched.
    func test_enforce_afterADownloadCompletes_neverEvictsTheDownloadThatJustFinished() async throws {
        let transport = FakeDownloadTransport()
        let dm = try await makeManager(transport: transport)
        try onDisk(dm, "blocker", kb: 20)   // unplayed: never evictable
        dm.storageContext = { guids in
            DownloadStorageContext(limitBytes: 30 * 1024, queuedGuids: [], playingGuid: nil,
                                   facts: Dictionary(uniqueKeysWithValues: guids.map {
                                       ($0, DownloadStorageFact(policy: .afterOneWeek, libraryPlayed: $0 == "new")) }))
        }

        try await finishDownload("new", on: dm, transport: transport)

        XCTAssertTrue(dm.isDownloaded("new"), "a download the user just asked for is not deleted as it lands")
        XCTAssertTrue(dm.localUrl(for: "new").map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
        XCTAssertTrue(dm.isDownloaded("blocker"))
        XCTAssertTrue(dm.autoDownloadsPausedForStorage, "the limit still can't be met, so automatic downloads stay paused")
    }

    /// `recordRequest`, `resume` and `retry` clear these when the user acts; a record left failed or paused whose
    /// background task then finished (after a relaunch) is only cleared by the finalization.
    func test_finishingADownload_clearsAFailureAndAPauseOnItsRecord() async throws {
        let transport = FakeDownloadTransport()
        let dm = try await makeManager(transport: transport)

        try await finishDownload("new", on: dm, transport: transport) {
            var record = dm.record(for: "new")
            record?.failure = .timedOut
            record?.isPaused = true
            if let record { dm.setRecord(record) }
            XCTAssertEqual(dm.record(for: "new")?.failure, .timedOut, "precondition: the record carries a failure")
        }

        XCTAssertTrue(dm.isDownloaded("new"))
        XCTAssertNil(dm.record(for: "new")?.failure, "a finished download is not a failed one")
        XCTAssertEqual(dm.record(for: "new")?.isPaused, false)
    }

    // MARK: - Making room by hand

    func test_aManualDelete_thatBringsUsageUnderTheLimit_liftsThePause() async throws {
        let dm = try await makeManager()
        try onDisk(dm, "a", kb: 20)
        try onDisk(dm, "b", kb: 20)
        dm.storageContext = context(limit: 30 * 1024)   // both unplayed: over the limit, and nothing is evictable
        dm.enforceStorageLimit()
        XCTAssertTrue(dm.autoDownloadsPausedForStorage, "precondition")

        dm.deleteDownload(guid: "b")   // the user, from the Downloads screen
        await dm.waitForSettledOperations()

        XCTAssertFalse(dm.isDownloaded("b"))
        XCTAssertFalse(dm.autoDownloadsPausedForStorage, "the footer must not outlive the room the user just made")
        XCTAssertTrue(dm.isDownloaded("a"))
    }

    func test_aManualDelete_thatLeavesUsageOver_keepsThePause_andReplansOnce() async throws {
        let dm = try await makeManager()
        for guid in ["a", "b", "c"] { try onDisk(dm, guid, kb: 20) }
        let asked = ContextCounter()
        dm.storageContext = counting(context(limit: 30 * 1024), asked)
        dm.enforceStorageLimit()
        let askedBeforeTheDelete = asked.count

        dm.deleteDownload(guid: "c")
        await dm.waitForSettledOperations()

        XCTAssertEqual(asked.count - askedBeforeTheDelete, 1, "one re-plan after the delete, and it does not chase itself")
        XCTAssertTrue(dm.autoDownloadsPausedForStorage, "40 KB of unplayed downloads still exceeds 30 KB")
        XCTAssertTrue(dm.isDownloaded("a") && dm.isDownloaded("b"))
    }

    /// The delete that makes room settles while another episode's finalization is still pending (held here, as a slow
    /// commit would be). The pause must not wait for unrelated work.
    func test_aManualDelete_liftsThePause_whileAnotherEpisodeIsStillFinalizing() async throws {
        let transport = FakeDownloadTransport()
        let dm = try await makeManager(transport: transport)
        try onDisk(dm, "a", kb: 20)
        try onDisk(dm, "b", kb: 20)
        dm.storageContext = context(limit: 30 * 1024)
        dm.enforceStorageLimit()
        XCTAssertTrue(dm.autoDownloadsPausedForStorage, "precondition")
        let gate = DownloadTestGate()
        dm.beforePublishingCommittedDownload = { _, _ in await gate.wait() }
        dm.download(request("new"))
        await dm.waitForSettledOperations()
        let started = try transport.lastStart(of: "new")
        dm.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                              location: try DownloadTestFiles.episodeFile(bytes: 16 * 1024),
                              responseStatus: 200, requestURL: started.url)   // pending until the gate opens

        dm.deleteDownload(guid: "b")
        await pollUntil { !dm.isDownloaded("b") }

        XCTAssertFalse(dm.isDownloaded("b"), "precondition: the delete settled")
        XCTAssertFalse(dm.autoDownloadsPausedForStorage, "an unrelated pending finalization must not keep the footer up")
        await gate.open()
        await dm.waitForSettledOperations()
    }

    func test_aFailedDelete_stillReplans_andLiftsAStalePause() async throws {
        let dm = try await makeManager()
        try onDisk(dm, "a", kb: 20)
        try onDisk(dm, "b", kb: 20)
        try undeletable(dm, "bad", kb: 1)
        dm.storageContext = context(limit: 30 * 1024)
        dm.enforceStorageLimit()
        XCTAssertTrue(dm.autoDownloadsPausedForStorage, "precondition")
        dm.storageContext = context(limit: 100 * 1024)   // room now, but nothing has re-planned yet

        dm.deleteDownload(guid: "bad")
        await dm.waitForSettledOperations()

        XCTAssertNotNil(dm.mutationFailures["bad"], "precondition: the delete failed")
        XCTAssertTrue(dm.isDownloaded("bad"))
        XCTAssertFalse(dm.autoDownloadsPausedForStorage, "a failed delete ends the batch like any other: the pause is re-checked")
    }

    /// A planned eviction that fails would, if re-planned naively, be planned and fail again forever.
    func test_aFailedEviction_isNotRetriedByTheReplanItTriggers() async throws {
        let dm = try await makeManager()
        try undeletable(dm, "stuck", kb: 20)
        dm.playedDates["stuck"] = Date(timeIntervalSince1970: 1)
        try onDisk(dm, "keep", kb: 20)
        let asked = ContextCounter()
        dm.storageContext = counting(context(limit: 10 * 1024), asked)

        dm.enforceStorageLimit()
        await dm.waitForSettledOperations()

        XCTAssertNotNil(dm.mutationFailures["stuck"], "precondition: the eviction failed")
        XCTAssertEqual(asked.count, 2, "the plan, then one re-plan that leaves the failed download alone")
        XCTAssertTrue(dm.isDownloaded("stuck") && dm.isDownloaded("keep"))
        XCTAssertTrue(dm.autoDownloadsPausedForStorage)
    }

    func test_manualDeletes_inABatch_recheckTheLimitOnce() async throws {
        let dm = try await makeManager()
        for guid in ["a", "b", "c", "d"] { try onDisk(dm, guid, kb: 20) }
        let asked = ContextCounter()
        let inner = context(limit: 30 * 1024)
        dm.storageContext = { guids in asked.count += 1; return inner(guids) }
        dm.enforceStorageLimit()
        XCTAssertTrue(dm.autoDownloadsPausedForStorage, "precondition")
        let askedBeforeTheDeletes = asked.count

        dm.deleteDownloads(guids: ["a", "b", "c"])   // Delete All for a show
        await dm.waitForSettledOperations()

        XCTAssertEqual(asked.count - askedBeforeTheDeletes, 1, "re-planned once for the batch, not once per file")
        XCTAssertFalse(dm.autoDownloadsPausedForStorage)
        XCTAssertEqual(Set(dm.downloadedFiles.keys), ["d"])
    }

    // MARK: - Reading the library only when over the limit

    func test_enforce_underTheLimit_doesNotAskForFacts_butOverTheLimitDoes() async throws {
        let dm = try await makeManager()
        try onDisk(dm, "x", kb: 20)
        let asked = ContextCounter()
        func contextWithCountedFacts(limit: Int64) -> @MainActor ([String]) -> DownloadStorageContext? {
            { _ in
                DownloadStorageContext(limitBytes: limit, queuedGuids: [], playingGuid: nil,
                                       facts: { asked.count += 1; return [:] }())
            }
        }

        dm.storageContext = contextWithCountedFacts(limit: 100 * 1024)
        dm.enforceStorageLimit()
        XCTAssertEqual(asked.count, 0, "under the limit there is nothing to plan, so the library is not read")
        XCTAssertFalse(dm.autoDownloadsPausedForStorage)

        dm.storageContext = contextWithCountedFacts(limit: 10 * 1024)
        dm.enforceStorageLimit()
        XCTAssertEqual(asked.count, 1, "control: over the limit the facts are read, once")
        XCTAssertTrue(dm.autoDownloadsPausedForStorage)

        dm.storageContext = contextWithCountedFacts(limit: 100 * 1024)
        dm.enforceStorageLimit()
        XCTAssertEqual(asked.count, 1, "back under the limit: no read, and the pause lifts")
        XCTAssertFalse(dm.autoDownloadsPausedForStorage)
    }

    // MARK: - Settings

    func test_storageLimitDefaultsToOff() throws {
        let suite = "dm-limit-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(settings.downloadStorageLimitBytes, 0)
        settings.downloadStorageLimitBytes = 5_000_000_000
        XCTAssertEqual(settings.downloadStorageLimitBytes, 5_000_000_000)
        XCTAssertEqual(SettingsManager.downloadStorageLimitChoices,
                       [0, 1_000_000_000, 2_000_000_000, 5_000_000_000, 10_000_000_000, 20_000_000_000])
    }

    // MARK: - Facts from the library

    func test_downloadStorageFacts_resolvePolicyAndPlayedState() async throws {
        let profileId = "test-profile-storage-facts"
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        addTeardownBlock {
            for key in ["activeProfileId", "subscriptionUrls_\(profileId)", "lastSubscriptionSync_\(profileId)",
                        "lastEpisodeActionSync_\(profileId)", "episodeActionMap", "syncConflictCounts", "serverProfiles"] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcastManager = PodcastManager(modelContext: container.mainContext)
        let settings = SettingsManager(defaults: try XCTUnwrap(UserDefaults(suiteName: defaultsSuite)))
        settings.defaultDownloadCleanupPolicy = .afterOneMonth
        let dm = try await makeManager()
        podcastManager.downloadManager = dm
        podcastManager.settingsManager = settings

        let neverShow = Podcast(url: "https://facts.example/never", title: "Never Show")
        var neverSettings = PodcastSettings()
        neverSettings.downloadCleanupPolicy = .never
        neverShow.settings = neverSettings
        let plainShow = Podcast(url: "https://facts.example/plain", title: "Plain Show")
        container.mainContext.insert(neverShow)
        container.mainContext.insert(plainShow)
        container.mainContext.insert(Episode(guid: "a-unplayed", title: "A1", podcast: neverShow))
        let aPlayed = Episode(guid: "a-played", title: "A2", podcast: neverShow)
        aPlayed.isPlayed = true
        container.mainContext.insert(aPlayed)
        let bPlayed = Episode(guid: "b-played", title: "B1", podcast: plainShow)
        bPlayed.isPlayed = true
        container.mainContext.insert(bPlayed)
        // One show with two rows for the same GUID (mid-migration duplicates): all played, or split.
        for (guid, played) in [("dup-played", true), ("dup-played", true), ("dup-split", true), ("dup-split", false)] {
            let row = Episode(guid: guid, title: guid, podcast: plainShow)
            row.isPlayed = played
            container.mainContext.insert(row)
        }
        try container.mainContext.save()
        for url in [neverShow.url, plainShow.url] { podcastManager.associateWithCurrentProfile(url: url) }
        podcastManager.loadSubscriptions()
        dm.setRecord(DownloadRecord(guid: "gone", title: "Gone", podcastTitle: "Unfollowed",
                                    podcastUrl: "https://facts.example/unfollowed", audioUrl: "https://facts.example/gone.mp3",
                                    artworkUrl: nil, durationSeconds: nil, pubDate: nil, episodeDescription: nil,
                                    capturedCleanupPolicy: .afterOneWeek))

        let facts = podcastManager.downloadStorageFacts(forGuids: ["a-unplayed", "a-played", "b-played", "dup-played", "dup-split", "gone", "nothing"])

        XCTAssertEqual(facts, [
            "a-unplayed": DownloadStorageFact(policy: .never, libraryPlayed: false, libraryUnplayed: true),
            "a-played": DownloadStorageFact(policy: .never, libraryPlayed: true),
            "b-played": DownloadStorageFact(policy: .afterOneMonth, libraryPlayed: true),
            "dup-played": DownloadStorageFact(policy: .afterOneMonth, libraryPlayed: true),
            "dup-split": DownloadStorageFact(policy: .afterOneMonth, libraryPlayed: false, libraryUnplayed: true),
            "gone": DownloadStorageFact(policy: .afterOneWeek, libraryPlayed: false),
            "nothing": DownloadStorageFact(policy: .afterOneMonth, libraryPlayed: false),
        ])
    }

    // MARK: - Source guards

    private func maskedSource(_ relativePath: String) throws -> [Character] {
        let url = SourceScanning.repoRoot().appendingPathComponent(relativePath)
        // Comments and string literals blanked, so prose can't add or hide a mention.
        return SourceScanning.masked(try String(contentsOf: url, encoding: .utf8))
    }

    /// The text between the braces of the function that starts with `signature`.
    private func body(of signature: String, in text: [Character], file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let start = try XCTUnwrap(SourceScanning.indices(of: signature, in: text).first,
                                  "\(signature) not found", file: file, line: line)
        let open = try XCTUnwrap(text[start...].firstIndex(of: "{"), file: file, line: line)
        let close = try XCTUnwrap(SourceScanning.matching(text, open: open), file: file, line: line)
        return String(text[open...close])
    }

    func test_autoDownloads_respectThePause() throws {
        let source = try maskedSource("YourPods/YourPods/State/PodcastManager.swift")
        for path in ["func processNewEpisodes(", "func autoDownloadExistingEpisodes(", "func drainPendingEpisodeActions("] {
            XCTAssertTrue(try body(of: path, in: source).contains("downloadManager.autoDownloadsPausedForStorage"),
                          "\(path) must honor the automatic download storage pause")
        }
    }

    func test_enforce_evictsOnlyThroughDeleteDownload_andOnlyOnceReady() throws {
        let source = try maskedSource("YourPods/YourPods/Services/DownloadManager.swift")
        let text = try body(of: "func enforceStorageLimit(", in: source)
        XCTAssertTrue(text.contains("guard isReady"), "the limit runs only once the manager is ready")
        XCTAssertTrue(text.contains("deleteDownload(guid:"), "eviction is a deleteDownload")
        for forbidden in ["removeItem(", "removeValue(", "removeAll(", "downloadedFiles["] {
            XCTAssertFalse(text.contains(forbidden), "eviction must not bypass deleteDownload with \(forbidden)")
        }
    }

    func test_facts_areOneBatchedFetch_neverPerGuid() throws {
        let source = try maskedSource("YourPods/YourPods/State/PodcastManager.swift")
        let text = try body(of: "func downloadStorageFacts(forGuids", in: source)
        XCTAssertEqual(SourceScanning.indices(of: "episodes(withGuids:", in: Array(text)).count, 1,
                       "one batched fetch for every guid")
        for forbidden in ["FetchDescriptor", "modelContext.fetch", "subscribedEpisode(", ".episodes.first", ".episodes.filter"] {
            XCTAssertFalse(text.contains(forbidden), "no per-guid lookup: \(forbidden)")
        }
    }

    func test_app_readsFactsOnlyWhenALimitIsSet_andEnforcesAtLaunchAndForeground() throws {
        let source = try maskedSource("YourPods/YourPods/YourPodsApp.swift")
        let assign = try XCTUnwrap(SourceScanning.indices(of: "download.storageContext =", in: source).first,
                                   "YourPodsApp wires storageContext")
        let limitGuard = try XCTUnwrap(SourceScanning.indices(of: "guard limit > 0", in: source).first { $0 > assign },
                                       "the closure returns early when the limit is Off")
        let facts = SourceScanning.indices(of: "downloadStorageFacts(", in: source)
        XCTAssertEqual(facts.count, 1)
        XCTAssertTrue(facts.allSatisfy { $0 > limitGuard }, "no store fetch before the Off early return")

        let calls = SourceScanning.indices(of: "enforceStorageLimit()", in: source)
        XCTAssertEqual(calls.count, 3, "download readiness, successful queue bootstrap retry, and foreground")
        let sweep = try XCTUnwrap(SourceScanning.indices(of: "downloadManager.cleanupExpiredDownloads(", in: source).first)
        XCTAssertTrue(calls.contains { $0 > sweep }, "the foreground call follows the cleanup sweep")
        XCTAssertTrue(calls.contains { $0 > assign && $0 < sweep }, "the readiness call follows the context wiring")

        // A Mac test host is the developer's real app and must write nothing: the launch eviction is registered only
        // where a launch attaches a sync profile, as the record backfill is.
        let decided = try XCTUnwrap(SourceScanning.indices(of: "attachesSyncProfile = SyncLifecyclePolicy", in: source).first,
                                    "the test-host decision")
        // The earlier queue-bootstrap retry has its own launchPersistence writer-gate assertion above.
        let readiness = try XCTUnwrap(calls.first { $0 > decided && $0 < sweep })
        XCTAssertGreaterThan(readiness, decided, "registered after the test-host decision, which is made later in init")
        let before = String(source[max(0, readiness - 120)..<readiness])
        XCTAssertTrue(before.contains("if attachesSyncProfile"), "inside the attachesSyncProfile gate")

        // The foreground eviction deletes files too, so it carries the same gate.
        let foreground = try XCTUnwrap(calls.first { $0 > sweep })
        let beforeForeground = String(source[max(0, foreground - 120)..<foreground])
        XCTAssertTrue(beforeForeground.contains("if attachesSyncProfile"), "the foreground call is inside the gate too")
    }

    // MARK: - Disk work on the main thread

    /// Each delete rewrote the whole played-dates file, so Delete All was quadratic in the downloads. A batch of deletes
    /// writes it once, after the last delete.
    func test_deleteAll_writesPlayedDatesOnce() async throws {
        let dm = try await makeManager()
        for index in 0..<20 {
            try onDisk(dm, "ep-\(index)", kb: 1)
            dm.markPlayed(guid: "ep-\(index)")
        }
        let before = dm.playedDatesWriteCount

        dm.deleteAllDownloads()
        await dm.waitForSettledOperations()

        XCTAssertEqual(dm.playedDatesWriteCount - before, 1)
        XCTAssertEqual(dm.downloadedFiles, [:])
        let reloaded = DownloadManager(downloadsDirectory: tempDir, transport: FakeDownloadTransport())
        managers.append(reloaded)
        XCTAssertEqual(reloaded.playedDates, [:], "the one write carries every delete")
    }

    /// The limit is planned on every finalization and every foreground, and each plan read every download's size from
    /// disk. A file's size is read once, and again only after its download is replaced.
    func test_fileSizes_areReadOncePerFile() async throws {
        let transport = FakeDownloadTransport()
        let dm = try await makeManager(transport: transport)
        for index in 0..<5 { try onDisk(dm, "ep-\(index)", kb: index + 1) }
        let before = dm.fileSizeReadCount

        XCTAssertEqual(dm.totalDownloadSize, 15 * 1024)
        XCTAssertEqual(dm.totalDownloadSize, 15 * 1024)
        XCTAssertEqual(dm.fileSizeReadCount - before, 5, "one read per file")

        let landed = DownloadRequest(queueItem: QueueItem(
            id: "landed", title: "landed", podcastTitle: "P", audioUrl: "https://m.example/landed.mp3",
            artworkUrl: nil, durationSeconds: nil, podcastUrl: "https://m.example/feed", pubDate: nil))
        for (kb, replaces) in [(16, false), (8, true)] {
            if replaces { dm.redownload(landed) } else { dm.download(landed) }
            await dm.waitForSettledOperations()
            let started = try transport.lastStart(of: "landed")
            dm.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                                  location: try DownloadTestFiles.episodeFile(bytes: kb * 1024),
                                  responseStatus: 200, requestURL: started.url)
            await dm.waitForSettledOperations()
            XCTAssertEqual(dm.fileSize(for: "landed"), Int64(kb * 1024), replaces ? "a replaced file is read again" : "landed")
        }
    }

    // MARK: - A delete already queued for a GUID

    func test_enforceTwiceBeforeTheEvictionsSettle_retiresEachEvictedDownloadOnce() async throws {
        let retirements = OSAllocatedUnfairLock(initialState: 0)
        let store = DownloadSourceMetadataStore(directory: tempDir, recoveryHook: { phase in
            if phase == .retiring { retirements.withLock { $0 += 1 } }
        })
        let dm = DownloadManager(downloadsDirectory: tempDir, sourceMetadataStore: store, transport: FakeDownloadTransport())
        managers.append(dm)
        try await dm.waitUntilReady()
        await dm.waitForSettledOperations()
        try onDisk(dm, "played", kb: 20)
        try onDisk(dm, "unplayed", kb: 20)
        dm.playedDates["played"] = Date(timeIntervalSince1970: 1)
        dm.storageContext = context(limit: 10 * 1024)

        dm.enforceStorageLimit()      // both launch registrations, back to back in readinessCallbacks
        dm.enforceStorageLimit()
        await dm.waitForSettledOperations()

        XCTAssertFalse(dm.isDownloaded("played"))
        XCTAssertTrue(dm.isDownloaded("unplayed"))
        XCTAssertEqual(retirements.withLock { $0 }, 1, "one delete per evicted download")
    }
}

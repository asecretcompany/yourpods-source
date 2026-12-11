// YourPodsTests/DownloadControlsTests.swift
import XCTest
@testable import YourPods

/// Pause, resume, cancel, retry and the relaunch. A manager starts its
/// transfers in a `Task` behind readiness and durable ownership acceptance. Resume/Retry also await
/// acceptance before touching the transport; settle tracked operations before inspecting the fake.
@MainActor
final class DownloadControlsTests: XCTestCase {

    private var tempDir: URL!
    private var fake: FakeDownloadTransport!
    private var dm: DownloadManager!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-controls-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        fake = FakeDownloadTransport()
        dm = DownloadManager(downloadsDirectory: tempDir, transport: fake)
        try await dm.waitUntilReady()
        // A request is decided once launch rehydration has finished. Several tests call `download` straight
        // away and read the row, so settle it here instead of leaning on main-actor ordering.
        await dm.waitForSettledOperations()
    }

    override func tearDown() async throws {
        await dm?.waitForSettledOperations()
        await dm?.waitForRecordWrites()
        dm = nil
        fake = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    private func item(_ guid: String) -> QueueItem {
        QueueItem(id: guid, title: guid, podcastTitle: "P", audioUrl: "https://o.example/\(guid).mp3",
                  artworkUrl: nil, durationSeconds: nil, podcastUrl: "", pubDate: nil)
    }

    private func record(_ guid: String) -> DownloadRecord {
        DownloadRecord(queueItem: item(guid))
    }

    @discardableResult
    private func start(_ guid: String, cellularAllowed: Bool = true) async throws -> FakeDownloadTransport.Started {
        dm.download(DownloadRequest(queueItem: item(guid)), cellularAllowed: cellularAllowed)
        await dm.waitForSettledOperations()
        return try fake.lastStart(of: guid)
    }

    private func resumeDataFile(for guid: String, in directory: URL? = nil) -> URL {
        (directory ?? tempDir).appendingPathComponent(".download-resume", isDirectory: true)
            .appendingPathComponent("\(DownloadsDirectoryTestSupport.safeFilePrefix(for: guid)).resumedata")
    }

    private func complete(_ started: FakeDownloadTransport.Started, with error: Error) {
        dm.handleTaskCompleted(taskIdentifier: started.taskIdentifier, context: started.context,
                               requestURL: started.url, error: error)
    }

    // MARK: - Pause

    func test_pause_savesResumeData_andMarksPaused() async throws {
        let started = try await start("a")
        fake.resumeDataToReturn["a"] = Data("resume-a".utf8)

        await dm.pause(guid: "a")

        XCTAssertEqual(fake.cancelledProducingData, [started.taskIdentifier])
        XCTAssertEqual(dm.activeDownloads["a"]?.status, .paused)
        XCTAssertTrue(dm.hasResumeData(for: "a"))
        XCTAssertEqual(try Data(contentsOf: resumeDataFile(for: "a")), Data("resume-a".utf8),
                       "resume data lives under .download-resume/")
        XCTAssertEqual(dm.record(for: "a")?.isPaused, true)
    }

    func test_pause_retiresTheTaskFirst_soTheCancellationCallbackIsNotAFailure() async throws {
        for arrivesWhileCancelling in [true, false] {
            let guid = arrivesWhileCancelling ? "during" : "after"
            let started = try await start(guid)
            fake.resumeDataToReturn[guid] = Data("x".utf8)
            let deliver = { self.complete(started, with: URLError(.cancelled)) }
            if arrivesWhileCancelling { fake.whileCancellingForResumeData = { _ in deliver() } }

            await dm.pause(guid: guid)
            if !arrivesWhileCancelling { deliver() }
            fake.whileCancellingForResumeData = nil

            XCTAssertEqual(dm.activeDownloads[guid]?.status, .paused, "\(guid): pausing must not mark the download Failed")
            XCTAssertNil(dm.activeDownloads[guid]?.failure, guid)
            XCTAssertNil(dm.record(for: guid)?.failure, guid)
            XCTAssertEqual(dm.record(for: guid)?.isPaused, true, guid)
        }
    }

    func test_canPause_isFalseUntilTheTransferRegisters() async throws {
        // The row appears the moment a download is requested; its transport task starts a turn later
        // (at launch, only once repair has finished). Pause can't act in between.
        dm.download(DownloadRequest(queueItem: item("early")))
        XCTAssertEqual(dm.activeDownloads["early"]?.status, .downloading, "precondition: the row is already there")
        XCTAssertFalse(dm.canPause(guid: "early"))
        await dm.pause(guid: "early")
        XCTAssertEqual(dm.activeDownloads["early"]?.status, .downloading, "a pause with no task to cancel does nothing")

        await dm.waitForSettledOperations()

        XCTAssertTrue(dm.canPause(guid: "early"))
        XCTAssertFalse(dm.canPause(guid: "nobody"))
    }

    func test_pause_ofAProtectedDownload_doesNothing() async throws {
        let gate = DownloadTestGate()
        dm.protectedDownloader = { _ in await gate.wait(); throw URLError(.cancelled) }
        var protectedItem = item("prot")
        protectedItem.authHeaders = ["Authorization": "Basic eA=="]
        dm.download(DownloadRequest(queueItem: protectedItem))
        XCTAssertEqual(dm.activeDownloads["prot"]?.isProtected, true, "precondition: a foreground download")
        XCTAssertFalse(dm.canPause(guid: "prot"))

        await dm.pause(guid: "prot")

        XCTAssertTrue(fake.cancelledProducingData.isEmpty, "cancelling a foreground Task yields no resume data")
        XCTAssertEqual(dm.activeDownloads["prot"]?.status, .downloading)
        XCTAssertNotEqual(dm.record(for: "prot")?.isPaused, true)

        dm.cancelDownload(guid: "prot")
        await gate.open()
        await dm.waitForSettledOperations()
    }

    func test_pause_afterTheFileHasArrived_leavesItsFinalizationAlone() async throws {
        // The task has finished and the file is being committed: pausing now would retire the token and
        // discard the finished file, leaving a paused row with nothing to resume.
        let started = try await start("fin")
        let reached = expectation(description: "committed, not yet published")
        let gate = DownloadTestGate()
        dm.beforePublishingCommittedDownload = { _, _ in reached.fulfill(); await gate.wait() }
        dm.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                              location: try DownloadTestFiles.episodeFile(), responseStatus: 200, requestURL: started.url)
        await fulfillment(of: [reached], timeout: 2)
        XCTAssertFalse(dm.canPause(guid: "fin"))

        await dm.pause(guid: "fin")
        XCTAssertTrue(fake.cancelledProducingData.isEmpty)
        XCTAssertNotEqual(dm.activeDownloads["fin"]?.status, .paused)
        await gate.open()
        await dm.waitForSettledOperations()

        XCTAssertTrue(dm.isDownloaded("fin"), "the finished file is kept")
    }

    // MARK: - Resume

    func test_resume_usesSavedResumeData() async throws {
        let started = try await start("b", cellularAllowed: false)
        fake.resumeDataToReturn["b"] = Data("resume-b".utf8)
        await dm.pause(guid: "b")

        dm.resume(guid: "b")
        XCTAssertEqual(dm.activeDownloads["b"]?.status, .downloading, "Resume updates its row immediately")
        await dm.waitForSettledOperations()

        let resumed = try XCTUnwrap(fake.resumed.first)
        XCTAssertEqual(fake.resumed.count, 1)
        XCTAssertEqual(resumed.data, Data("resume-b".utf8))
        XCTAssertEqual(resumed.session, .wifiOnly, "a download resumes on the session it belongs to")
        XCTAssertEqual(resumed.context.guid, "b")
        XCTAssertEqual(dm.activeDownloads["b"]?.status, .downloading)
        XCTAssertFalse(dm.hasResumeData(for: "b"), "the data is spent once the task exists")
        XCTAssertEqual(dm.record(for: "b")?.isPaused, false)

        // The old task's cancellation arrives late: its identifier is retired, the resumed task has a fresh token.
        complete(started, with: URLError(.cancelled))
        XCTAssertEqual(dm.activeDownloads["b"]?.status, .downloading)
        dm.handleTaskProgress(taskIdentifier: resumed.taskIdentifier, context: resumed.context, written: 10, expected: 40)
        XCTAssertEqual(dm.activeDownloads["b"]?.bytesWritten, 10, "the resumed task is the registered transfer")
    }

    func test_resume_withoutResumeData_startsOver() async throws {
        try await start("c")
        await dm.pause(guid: "c")   // the fake returns no data

        dm.resume(guid: "c")
        await dm.waitForSettledOperations()

        XCTAssertEqual(fake.started.filter { $0.context.guid == "c" }.count, 2)
        XCTAssertTrue(fake.resumed.isEmpty)
        XCTAssertEqual(dm.activeDownloads["c"]?.status, .downloading)
        XCTAssertEqual(dm.record(for: "c")?.isPaused, false)
    }

    func test_aRequestForAPausedDownload_isRefused_soAnAutomaticDownloadCannotUndoThePause() async throws {
        try await start("d")
        fake.resumeDataToReturn["d"] = Data("resume-d".utf8)
        await dm.pause(guid: "d")
        await dm.waitForRecordWrites()
        let before = dm.record(for: "d")

        // What an automatic download, Siri or a tap does.
        dm.download(DownloadRequest(queueItem: item("d")))
        dm.downloadEpisode(guid: "d", audioUrl: "https://o.example/d.mp3")
        await dm.waitForSettledOperations()

        XCTAssertEqual(fake.started.filter { $0.context.guid == "d" }.count, 1)
        XCTAssertEqual(dm.activeDownloads["d"]?.status, .paused)
        XCTAssertEqual(dm.record(for: "d"), before, "the record keeps its pause flag")
        XCTAssertEqual(dm.record(for: "d")?.isPaused, true)
        XCTAssertTrue(dm.hasResumeData(for: "d"), "and the saved data survives")
    }

    // MARK: - Cancel, retry, remove

    func test_cancel_ofAPausedDownload_forgetsItsRowRecordAndResumeData() async throws {
        try await start("e")
        fake.resumeDataToReturn["e"] = Data("x".utf8)
        await dm.pause(guid: "e")
        XCTAssertTrue(dm.hasResumeData(for: "e"), "precondition")

        dm.cancelDownload(guid: "e")
        await dm.waitForRecordWrites()

        XCTAssertNil(dm.activeDownloads["e"])
        XCTAssertNil(dm.record(for: "e"))
        XCTAssertFalse(dm.hasResumeData(for: "e"))
    }

    func test_cancel_ofALiveDownload_cancelsItsTaskByIdentifier_andForgetsTheRecord() async throws {
        let started = try await start("l")

        dm.cancelDownload(guid: "l")
        await dm.waitForRecordWrites()

        XCTAssertEqual(fake.cancelled, [started.taskIdentifier])
        XCTAssertNil(dm.activeDownloads["l"])
        XCTAssertNil(dm.record(for: "l"))
    }

    func test_cancel_whilePausing_leavesNothingBehind() async throws {
        try await start("w")
        fake.resumeDataToReturn["w"] = Data("late".utf8)
        let manager: DownloadManager = dm
        fake.whileCancellingForResumeData = { _ in manager.cancelDownload(guid: "w") }

        await dm.pause(guid: "w")
        fake.whileCancellingForResumeData = nil
        await dm.waitForRecordWrites()

        XCTAssertNil(dm.activeDownloads["w"])
        XCTAssertNil(dm.record(for: "w"))
        XCTAssertFalse(dm.hasResumeData(for: "w"), "data that arrives after a cancel is not kept")
    }

    func test_cancel_ofADownloadThatIsOnDisk_keepsItsRecord() async throws {
        dm.downloadedFiles["f"] = tempDir.appendingPathComponent("f.mp3")
        dm.setRecord(record("f"))

        dm.cancelDownload(guid: "f")
        await dm.waitForRecordWrites()

        XCTAssertNotNil(dm.record(for: "f"), "the record names a file that is still there")
    }

    func test_retry_restartsAFailedDownload_andRemoveForgetsIt() async throws {
        let e = try await start("e2")
        let f = try await start("f2")
        complete(e, with: URLError(.timedOut))
        complete(f, with: URLError(.timedOut))
        XCTAssertEqual(dm.activeDownloads["e2"]?.status, .failed, "precondition")
        fake.started.removeAll()

        dm.retry(guid: "e2")
        dm.removeFailed(guid: "f2")
        await dm.waitForSettledOperations()
        await dm.waitForRecordWrites()

        XCTAssertEqual(fake.started.map(\.context.guid), ["e2"])
        XCTAssertEqual(dm.activeDownloads["e2"]?.status, .downloading)
        XCTAssertNil(dm.record(for: "e2")?.failure)
        XCTAssertNil(dm.activeDownloads["f2"])
        XCTAssertNil(dm.record(for: "f2"))
    }

    func test_retry_resumesFromThePartialDataTheServerHandedBack() async throws {
        let started = try await start("g")
        let partial = Data("partial-g".utf8)
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost,
                            userInfo: [NSURLSessionDownloadTaskResumeData: partial])

        complete(started, with: error)
        XCTAssertEqual(dm.activeDownloads["g"]?.failure, .noConnection)
        XCTAssertTrue(dm.hasResumeData(for: "g"))

        dm.retry(guid: "g")
        XCTAssertEqual(dm.activeDownloads["g"]?.status, .downloading, "Retry updates its row immediately")
        await dm.waitForSettledOperations()

        XCTAssertEqual(fake.resumed.first?.data, partial)
        XCTAssertEqual(dm.activeDownloads["g"]?.status, .downloading)
    }

    func test_aFreshDownload_discardsPartialDataTheServerHandedBackEarlier() async throws {
        let started = try await start("s")
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                            userInfo: [NSURLSessionDownloadTaskResumeData: Data("stale".utf8)])
        complete(started, with: error)
        XCTAssertTrue(dm.hasResumeData(for: "s"), "precondition")

        dm.download(DownloadRequest(queueItem: item("s")))   // a tap on the Failed row, not Retry

        XCTAssertFalse(dm.hasResumeData(for: "s"), "a fresh transfer invalidates partial data")
        await dm.waitForSettledOperations()
        XCTAssertEqual(fake.started.filter { $0.context.guid == "s" }.count, 2)
        XCTAssertTrue(fake.resumed.isEmpty)
    }

    func test_removeFailed_ofARowThatStrandedItsToken_letsTheDownloadStartAgain() async throws {
        let started = try await start("z")
        // A failed row with a live token behind it, as a mis-delivered completion could leave.
        dm.activeDownloads["z"]?.status = .failed

        dm.removeFailed(guid: "z")
        XCTAssertEqual(fake.cancelled, [started.taskIdentifier], "the stranded task is cancelled by identifier")
        dm.download(DownloadRequest(queueItem: item("z")))
        await dm.waitForSettledOperations()

        XCTAssertEqual(fake.started.filter { $0.context.guid == "z" }.count, 2)
    }

    // MARK: - Retire before cancel

    /// `deleteDownload` retires the task's token before it cancels the task, so the cancellation callback is
    /// dropped. The fake delivers it from inside `cancel`; a delete that cancelled first would have it accepted
    /// and the download's record marked Failed (a delete keeps the record of a download with no file). The
    /// only control whose order the outcome shows (pause has its own test, with an `await` between).
    func test_delete_retiresTheTaskBeforeCancelling_soAnInlineCancellationIsNotRecordedAsAFailure() async throws {
        let started = try await start("retire-delete")
        fake.whileCancelling = { _ in self.complete(started, with: URLError(.cancelled)) }

        dm.deleteDownload(guid: "retire-delete")
        fake.whileCancelling = nil
        await dm.waitForSettledOperations()
        await dm.waitForRecordWrites()

        XCTAssertEqual(fake.cancelled, [started.taskIdentifier])
        XCTAssertNil(dm.activeDownloads["retire-delete"])
        XCTAssertNil(dm.record(for: "retire-delete")?.failure, "the cancellation callback must not be recorded as a failure")
    }

    /// Cancel and Remove retire and cancel in one synchronous turn and then remove the row and the record, so
    /// the order between the two is not visible in the outcome: this pins only that an inline cancellation
    /// callback leaves no Failed row or recorded failure behind.
    func test_cancelAndRemoveFailed_leaveNoFailureBehind_whenTheCancellationCallbackArrivesInline() async throws {
        let controls: [(name: String, run: (String) -> Void)] = [
            ("cancel", { self.dm.cancelDownload(guid: $0) }),
            ("removeFailed", { guid in
                self.dm.activeDownloads[guid]?.status = .failed   // a stranded token behind a Failed row
                self.dm.removeFailed(guid: guid)
            }),
        ]
        for (name, run) in controls {
            let guid = "retire-\(name)"
            let started = try await start(guid)
            fake.whileCancelling = { _ in self.complete(started, with: URLError(.cancelled)) }

            run(guid)
            fake.whileCancelling = nil
            await dm.waitForSettledOperations()
            await dm.waitForRecordWrites()

            XCTAssertEqual(fake.cancelled.filter { $0 == started.taskIdentifier }.count, 1, "\(name): the task was cancelled")
            XCTAssertNil(dm.activeDownloads[guid], "\(name): the cancellation callback must not put a Failed row back")
            XCTAssertNil(dm.record(for: guid)?.failure, name)
        }
    }

    func test_retry_ignoresALateCallbackFromTheTaskItReplaces() async throws {
        let old = try await start("late")
        complete(old, with: URLError(.timedOut))

        dm.retry(guid: "late")
        await dm.waitForSettledOperations()
        complete(old, with: URLError(.timedOut))   // a duplicate delivery for the task that already failed

        XCTAssertEqual(dm.activeDownloads["late"]?.status, .downloading)
        XCTAssertNil(dm.activeDownloads["late"]?.failure)
        XCTAssertNil(dm.record(for: "late")?.failure)
    }

    // MARK: - A refused request leaves the record alone

    func test_aRefusedRequest_writesNoRecord() async throws {
        dm.downloadedFiles["on-disk"] = tempDir.appendingPathComponent("on-disk.mp3")
        let known = record("on-disk")
        dm.setRecord(known)
        let changed = QueueItem(id: "on-disk", title: "A different title", podcastTitle: "P",
                                audioUrl: "https://o.example/on-disk.mp3", artworkUrl: nil, durationSeconds: nil,
                                podcastUrl: "", pubDate: nil)
        let noAudio = QueueItem(id: "no-audio", title: "no-audio", podcastTitle: "P", audioUrl: "",
                                artworkUrl: nil, durationSeconds: nil, podcastUrl: "", pubDate: nil)
        let badURL = QueueItem(id: "bad-url", title: "bad-url", podcastTitle: "P", audioUrl: "https://[bad/x.mp3",
                               artworkUrl: nil, durationSeconds: nil, podcastUrl: "https://o.example/feed", pubDate: nil)

        dm.download(DownloadRequest(queueItem: changed))   // the file is already there
        dm.download(DownloadRequest(queueItem: noAudio))   // nothing to download
        dm.download(DownloadRequest(queueItem: badURL))    // a URL that URL(string:) rejects
        dm.redownload(DownloadRequest(queueItem: badURL))  // a replacement of one
        await dm.waitForSettledOperations()
        await dm.waitForRecordWrites()

        XCTAssertEqual(dm.record(for: "on-disk"), known, "a request startDownload refuses must not merge into the record")
        XCTAssertNil(dm.record(for: "no-audio"), "and must not create one")
        XCTAssertNil(dm.record(for: "bad-url"), "an unparsable audio URL is refused too")
        XCTAssertTrue(fake.started.isEmpty)
        XCTAssertNil(dm.activeDownloads["on-disk"])
        XCTAssertNil(dm.activeDownloads["no-audio"])
        XCTAssertNil(dm.activeDownloads["bad-url"])
        let onDisk = try await dm.sourceMetadataStore.records()
        XCTAssertNil(onDisk["no-audio"], "nothing reached the file either")
        XCTAssertNil(onDisk["bad-url"])
    }

    // MARK: - Relaunch

    func test_rehydrate_registersALiveTask_soItsProgressShowsAndItCanBeCancelled() async throws {
        let context = DownloadTaskSourceContext(guid: "live", podcastURL: "https://n.example/feed",
                                                originalAudioURL: "https://n.example/live.mp3")
        let id = DownloadTaskID.make(taskIdentifier: 3, session: .wifiOnly)
        dm.setRecord(record("live"))
        fake.tasks = [DownloadTransportTask(taskIdentifier: id, context: context, session: .wifiOnly,
                                            bytesReceived: 100, bytesExpected: 400)]

        await dm.rehydrate()

        XCTAssertEqual(dm.activeDownloads["live"]?.status, .downloading)
        XCTAssertEqual(dm.activeDownloads["live"]?.session, .wifiOnly)
        XCTAssertEqual(dm.activeDownloads["live"]?.progress ?? 0, 0.25, accuracy: 0.001)
        dm.handleTaskProgress(taskIdentifier: id, context: context, written: 200, expected: 400)
        XCTAssertEqual(dm.activeDownloads["live"]?.progress ?? 0, 0.5, accuracy: 0.001,
                       "a download still running after a relaunch shows its progress")
        dm.cancelDownload(guid: "live")
        XCTAssertEqual(fake.cancelled, [id], "the live task's identifier was registered")
    }

    func test_rehydrate_skipsAGuidThatAlreadyHoldsATransferToken() async throws {
        // A delegate callback reached the manager before rehydrate did: the finish was already delivered.
        let context = DownloadTaskSourceContext(guid: "x", podcastURL: nil, originalAudioURL: "https://m.example/x.mp3")
        let id = DownloadTaskID.make(taskIdentifier: 9, session: .anyNetwork)
        dm.setRecord(record("x"))
        let reached = expectation(description: "committed, not yet published")
        let gate = DownloadTestGate()
        dm.beforePublishingCommittedDownload = { _, _ in reached.fulfill(); await gate.wait() }
        dm.handleTaskFinished(taskIdentifier: id, context: context, location: try DownloadTestFiles.episodeFile(),
                              responseStatus: 200, requestURL: URL(string: "https://m.example/x.mp3")!)
        await fulfillment(of: [reached], timeout: 2)
        fake.tasks = [DownloadTransportTask(taskIdentifier: id, context: context, session: .anyNetwork,
                                            bytesReceived: 10, bytesExpected: 10)]

        await dm.rehydrate()

        XCTAssertNil(dm.activeDownloads["x"], "a transfer whose finish was delivered must not reappear as downloading")
        await gate.open()
        await dm.waitForSettledOperations()
        XCTAssertTrue(dm.isDownloaded("x"))
        XCTAssertNil(dm.activeDownloads["x"], "and finishing it still cleans its row up")
    }

    func test_pausedDownload_survivesARelaunch_andResumesFromItsSavedData() async throws {
        try await start("g2")
        let saved = Data(repeating: 0x07, count: 16 * 1024)   // larger than the 8 KB launch-repair floor
        fake.resumeDataToReturn["g2"] = saved
        await dm.pause(guid: "g2")
        dm.setRecord(record("lost"))   // a record with no task and no data
        await dm.waitForRecordWrites()
        XCTAssertTrue(dm.hasResumeData(for: "g2"), "precondition")

        let relaunchedFake = FakeDownloadTransport()
        let relaunched = DownloadManager(downloadsDirectory: tempDir, transport: relaunchedFake)
        try await relaunched.waitUntilReady()
        await relaunched.rehydrate()

        XCTAssertTrue(relaunched.downloadedFiles.isEmpty, "launch repair must not adopt resume data as an episode")
        XCTAssertEqual(relaunched.activeDownloads["g2"]?.status, .paused)
        XCTAssertEqual(relaunched.activeDownloads["lost"]?.status, .failed)
        XCTAssertEqual(relaunched.activeDownloads["lost"]?.failure, .interrupted)

        relaunched.resume(guid: "g2")
        XCTAssertEqual(relaunched.activeDownloads["g2"]?.status, .downloading, "Resume updates its restored row immediately")
        await relaunched.waitForSettledOperations()

        XCTAssertEqual(relaunchedFake.resumed.first?.data, saved)
        XCTAssertEqual(relaunchedFake.resumed.first?.context.guid, "g2")
        await relaunched.waitForRecordWrites()
        await relaunched.waitForSettledOperations()
    }

    func test_rehydrate_cancelsASecondLiveTaskForTheSameDownload_andNeverRegistersIt() async throws {
        let context = DownloadTaskSourceContext(guid: "twice", podcastURL: nil, originalAudioURL: "https://m.example/twice.mp3")
        let first = DownloadTaskID.make(taskIdentifier: 4, session: .anyNetwork)
        let second = DownloadTaskID.make(taskIdentifier: 5, session: .wifiOnly)
        func live(_ id: Int, _ session: DownloadSessionKind) -> DownloadTransportTask {
            DownloadTransportTask(taskIdentifier: id, context: context, session: session, bytesReceived: 0, bytesExpected: 0)
        }
        dm.setRecord(record("twice"))
        fake.tasks = [live(first, .anyNetwork), live(second, .wifiOnly)]

        await dm.rehydrate()

        XCTAssertEqual(fake.cancelled, [second], "the duplicate is cancelled; the first registration stands")
        // The duplicate's callbacks are dropped while the first holds the token ...
        dm.handleTaskProgress(taskIdentifier: second, context: context, written: 99, expected: 100)
        XCTAssertEqual(dm.activeDownloads["twice"]?.bytesWritten, 0)
        dm.handleTaskProgress(taskIdentifier: first, context: context, written: 10, expected: 40)
        XCTAssertEqual(dm.activeDownloads["twice"]?.bytesWritten, 10, "the first task is the registered transfer")

        // ... and after it, because the duplicate was retired before it was cancelled: with no token held
        // a late cancellation would otherwise count as a delivery after a relaunch and put a Failed row back.
        dm.cancelDownload(guid: "twice")
        dm.handleTaskCompleted(taskIdentifier: second, context: context, requestURL: nil, error: URLError(.cancelled))
        XCTAssertNil(dm.activeDownloads["twice"])
        XCTAssertEqual(fake.cancelled, [second, first])
    }

    func test_rehydrate_calledAgain_cancelsTheNewTaskInsteadOfRegisteringIt() async throws {
        let context = DownloadTaskSourceContext(guid: "again", podcastURL: nil, originalAudioURL: "https://m.example/again.mp3")
        let first = DownloadTaskID.make(taskIdentifier: 4, session: .anyNetwork)
        let second = DownloadTaskID.make(taskIdentifier: 5, session: .anyNetwork)
        dm.setRecord(record("again"))
        fake.tasks = [DownloadTransportTask(taskIdentifier: first, context: context, session: .anyNetwork,
                                            bytesReceived: 0, bytesExpected: 0)]
        await dm.rehydrate()
        fake.tasks = [DownloadTransportTask(taskIdentifier: second, context: context, session: .anyNetwork,
                                            bytesReceived: 0, bytesExpected: 0)]

        await dm.rehydrate()
        dm.cancelDownload(guid: "again")

        XCTAssertEqual(fake.cancelled, [second, first], "a second pass cancels the stray and leaves the first registered")
    }

    // MARK: - Requests during the launch window

    /// A manager is not ready, and has loaded no record, until launch repair finishes; a request made then
    /// used to write a fresh record over the paused one and delete the saved data. Requests wait for the
    /// manager to be ready and rehydrated, and are then refused like any request for a paused row.
    func test_aRequestBeforeReadiness_cannotUndoAPause() async throws {
        try await start("pre")
        fake.resumeDataToReturn["pre"] = Data(repeating: 0x07, count: 16 * 1024)
        await dm.pause(guid: "pre")
        await dm.waitForRecordWrites()
        let stored = try await DownloadRecordFixtures.onDisk(in: tempDir)
        let before = try XCTUnwrap(stored["pre"])
        XCTAssertTrue(before.isPaused, "precondition")
        XCTAssertTrue(dm.hasResumeData(for: "pre"), "precondition")

        let relaunchedFake = FakeDownloadTransport()
        let relaunched = DownloadManager(downloadsDirectory: tempDir, transport: relaunchedFake)
        relaunched.download(DownloadRequest(queueItem: item("pre")))   // before the first suspension: nothing is loaded
        try await relaunched.waitUntilReady()
        await relaunched.waitForSettledOperations()
        await relaunched.waitForRecordWrites()

        XCTAssertEqual(relaunched.activeDownloads["pre"]?.status, .paused)
        XCTAssertTrue(relaunched.hasResumeData(for: "pre"), "the saved data survives")
        XCTAssertEqual(relaunched.record(for: "pre"), before, "the record is unchanged")
        let after = try await DownloadRecordFixtures.onDisk(in: tempDir)
        XCTAssertEqual(after["pre"], before, "and so is the file")
        XCTAssertTrue(relaunchedFake.started.isEmpty)
        XCTAssertTrue(relaunchedFake.resumed.isEmpty)
    }

    /// Ready is not enough: `rehydrate` is still asking the sessions what they are running. A request in that
    /// gap used to start a second transfer beside the one from the last launch.
    func test_aRequestBeforeRehydrationFinishes_startsNoSecondTransfer() async throws {
        let context = DownloadTaskSourceContext(guid: "busy", podcastURL: nil, originalAudioURL: "https://o.example/busy.mp3")
        let id = DownloadTaskID.make(taskIdentifier: 6, session: .anyNetwork)
        let relaunchedFake = FakeDownloadTransport()
        let gate = DownloadTestGate()
        relaunchedFake.allTasksGate = gate
        relaunchedFake.tasks = [DownloadTransportTask(taskIdentifier: id, context: context, session: .anyNetwork,
                                                      bytesReceived: 10, bytesExpected: 100)]
        let relaunched = DownloadManager(downloadsDirectory: tempDir, transport: relaunchedFake)
        try await relaunched.waitUntilReady()   // ready; rehydration is waiting on the sessions

        relaunched.download(DownloadRequest(queueItem: item("busy")))
        XCTAssertNil(relaunched.activeDownloads["busy"], "the request waits for rehydration")
        await gate.open()
        await relaunched.waitForSettledOperations()

        XCTAssertTrue(relaunchedFake.started.isEmpty, "no second transfer beside the live task")
        XCTAssertEqual(relaunched.activeDownloads["busy"]?.status, .downloading)
        relaunched.cancelDownload(guid: "busy")
        XCTAssertEqual(relaunchedFake.cancelled, [id], "the live task is the registered transfer")
        await relaunched.waitForRecordWrites()
        await relaunched.waitForSettledOperations()
    }

    func test_aRequestBeforeRehydration_isDecidedOnceItFinishes_likeAnyRequest() async throws {
        let relaunchedFake = FakeDownloadTransport()
        let relaunched = DownloadManager(downloadsDirectory: tempDir, transport: relaunchedFake)

        relaunched.download(DownloadRequest(queueItem: item("held-1")), cellularAllowed: false)
        relaunched.redownload(DownloadRequest(queueItem: QueueItem(
            id: "held-2", title: "held-2", podcastTitle: "P", audioUrl: "https://o.example/held-2.mp3",
            artworkUrl: nil, durationSeconds: nil, podcastUrl: "https://o.example/feed", pubDate: nil)))
        XCTAssertTrue(relaunched.activeDownloads.isEmpty, "nothing starts before the manager is ready")
        await relaunched.waitForSettledOperations()
        await relaunched.waitForRecordWrites()

        XCTAssertEqual(relaunchedFake.started.map(\.context.guid), ["held-1", "held-2"], "in the order they were made")
        XCTAssertEqual(relaunchedFake.started.first?.session, .wifiOnly, "with the arguments they were made with")
        XCTAssertNotNil(relaunched.record(for: "held-1"))
        await relaunched.waitForSettledOperations()
    }

    // MARK: - A download requested again after a retire

    func test_aDownloadRequestedAgainAfterCancelRemoveOrDelete_acceptsItsNewTasksCallbacks() async throws {
        let controls: [(name: String, retire: @MainActor (String) async throws -> Void)] = [
            ("cancel", { self.dm.cancelDownload(guid: $0) }),
            ("removeFailed", { guid in
                self.dm.activeDownloads[guid]?.status = .failed   // a stranded token behind a Failed row
                self.dm.removeFailed(guid: guid)
            }),
            ("delete-in-flight", { self.dm.deleteDownload(guid: $0) }),
            ("delete-finished", { guid in                         // listened, cleaned up, downloaded again
                let first = try self.fake.lastStart(of: guid)
                self.dm.handleTaskFinished(taskIdentifier: first.taskIdentifier, context: first.context,
                    location: try DownloadTestFiles.episodeFile(), responseStatus: 200, requestURL: first.url)
                await self.dm.waitForSettledOperations()
                XCTAssertTrue(self.dm.isDownloaded(guid), "precondition: the first download landed")
                self.dm.deleteDownload(guid: guid)
            }),
        ]
        for (name, retire) in controls {
            let guid = "again-\(name)"
            let first = try await start(guid)
            try await retire(guid)
            await dm.waitForSettledOperations()
            await dm.waitForRecordWrites()
            XCTAssertNil(dm.activeDownloads[guid], "\(name): precondition, the row is gone")

            let second = try await start(guid)
            XCTAssertEqual(fake.started.filter { $0.context.guid == guid }.count, 2, "\(name): precondition")
            // The retired first task stays fenced: its late callbacks change nothing on the new row.
            dm.handleTaskProgress(taskIdentifier: first.taskIdentifier, context: first.context, written: 30, expected: 40)
            XCTAssertEqual(dm.activeDownloads[guid]?.bytesWritten, 0, "\(name): the old task's progress is ignored")
            dm.handleTaskFinished(taskIdentifier: first.taskIdentifier, context: first.context,
                location: try DownloadTestFiles.episodeFile(), responseStatus: 200, requestURL: first.url)
            await dm.waitForSettledOperations()
            XCTAssertFalse(dm.isDownloaded(guid), "\(name): the old task's file is not installed")
            XCTAssertEqual(dm.activeDownloads[guid]?.status, .downloading, "\(name): the new row is untouched")
            dm.handleTaskProgress(taskIdentifier: second.taskIdentifier, context: second.context, written: 10, expected: 40)
            XCTAssertEqual(dm.activeDownloads[guid]?.bytesWritten, 10, "\(name): the new task's progress")
            dm.handleTaskFinished(taskIdentifier: second.taskIdentifier, context: second.context,
                location: try DownloadTestFiles.episodeFile(), responseStatus: 200, requestURL: second.url)
            await dm.waitForSettledOperations()
            XCTAssertTrue(dm.isDownloaded(guid), "\(name): the new task's file is kept")
            XCTAssertNil(dm.activeDownloads[guid], "\(name): and its row cleared")
        }
    }

    func test_aDownloadResumedAfterAnEarlierRetire_acceptsTheResumedTasksCallbacks() async throws {
        let guid = "again-resume"
        try await start(guid)
        dm.cancelDownload(guid: guid)
        await dm.waitForSettledOperations()
        try await start(guid)
        fake.resumeDataToReturn[guid] = Data("r".utf8)
        await dm.pause(guid: guid)
        XCTAssertEqual(dm.activeDownloads[guid]?.status, .paused, "precondition")
        dm.resume(guid: guid)                                  // restart's resume branch mints another token
        await dm.waitForSettledOperations()
        let resumed = try XCTUnwrap(fake.resumed.last { $0.context.guid == guid })
        dm.handleTaskProgress(taskIdentifier: resumed.taskIdentifier, context: resumed.context, written: 10, expected: 40)
        XCTAssertEqual(dm.activeDownloads[guid]?.bytesWritten, 10)
    }

    // MARK: - A delete repeated before the first settles

    /// A repeat delete is a no-op only while nothing new is in flight: one for a transfer started
    /// after the first delete was queued must still tear that transfer down.
    func test_aDeleteRepeated_forATransferStartedBeforeTheFirstDeleteSettled_stillTearsItDown() async throws {
        let guid = "redelete"
        try await start(guid)
        dm.deleteDownload(guid: guid)                              // queued, not yet settled
        dm.download(DownloadRequest(queueItem: item(guid)))        // requested again at once
        XCTAssertNotNil(dm.activeDownloads[guid], "precondition: a new transfer is live")
        dm.deleteDownload(guid: guid)
        await dm.waitForSettledOperations()
        XCTAssertNil(dm.activeDownloads[guid], "the new transfer's row is gone")
        let starts = fake.started.filter { $0.context.guid == guid }
        XCTAssertEqual(starts.count, 1, "the repeat delete stopped the new transfer before it reached the transport")
        XCTAssertEqual(starts.filter { !fake.cancelled.contains($0.taskIdentifier) }.count, 0,
                       "no transport task is left running")
        XCTAssertFalse(dm.isDownloaded(guid))
    }

    // MARK: - The installed file's extension

    func test_aFinishedDownload_isInstalledUnderAnAudioExtension_whateverTheURLPathEndsIn() async throws {
        let cases: [(guid: String, audioUrl: String, mime: String?, ext: String)] = [
            ("php", "https://o.example/dl.php?id=9", nil, "mp3"),
            ("json", "https://o.example/episode.json", nil, "mp3"),   // today: never installs (unsafePath)
            ("bare", "https://o.example/stream", nil, "mp3"),
            ("mime", "https://o.example/stream?id=2", "audio/mp4", "m4a"),
            ("m4a", "https://o.example/ep.m4a", nil, "m4a"),
            ("m4v", "https://o.example/ep.m4v", "video/x-m4v", "m4v"),
            ("mov", "https://o.example/ep.mov", "video/quicktime", "mov"),
            ("m4v-mime", "https://o.example/stream?id=3", "video/x-m4v", "m4v"),
            ("mov-mime", "https://o.example/stream?id=4", "video/quicktime", "mov"),
            ("x-aac", "https://o.example/stream?id=5", "audio/x-aac", "aac"),
        ]
        for c in cases {
            dm.download(DownloadRequest(queueItem: QueueItem(id: c.guid, title: c.guid, podcastTitle: "P",
                audioUrl: c.audioUrl, artworkUrl: nil, durationSeconds: nil, podcastUrl: "", pubDate: nil)))
            await dm.waitForSettledOperations()
            let started = try fake.lastStart(of: c.guid)
            dm.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                location: try DownloadTestFiles.episodeFile(), responseStatus: 200, requestURL: started.url, mimeType: c.mime)
            await dm.waitForSettledOperations()
            XCTAssertEqual(dm.localUrl(for: c.guid)?.pathExtension, c.ext, c.guid)
        }
    }

    // MARK: - Elsewhere in the app

    func test_pausedCountsAsInProgressElsewhere() {
        XCTAssertTrue(EpisodeDownloadHelper.isDownloadInProgress(
            DownloadTask(guid: "h", url: "", progress: 0.3, status: .paused)))
    }
}

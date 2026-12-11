// YourPodsTests/DownloadTransportTests.swift
import XCTest
@testable import YourPods

/// The two background sessions behind `DownloadTransport`, and what the
/// manager does with their callbacks. `DownloadManager` starts its transfers in a `Task` behind
/// `waitUntilReady()`, so every test settles the manager before it reads `fake.started`.
@MainActor
final class DownloadTransportTests: XCTestCase {

    private final class CallCounter { var count = 0 }

    private var tempDir: URL!
    private var fake: FakeDownloadTransport!
    private var dm: DownloadManager!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-transport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        DownloadManager.current = nil
        DownloadManager.pendingBackgroundSessionCompletionHandlers = [:]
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
        DownloadManager.current = nil
        DownloadManager.pendingBackgroundSessionCompletionHandlers = [:]
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    private func request(_ guid: String) -> DownloadRequest {
        DownloadRequest(queueItem: QueueItem(id: guid, title: guid, podcastTitle: "P",
                                             audioUrl: "https://m.example/\(guid).mp3", artworkUrl: nil,
                                             durationSeconds: nil, podcastUrl: "", pubDate: nil))
    }

    /// Requests a download and returns the transport task it produced.
    @discardableResult
    private func start(_ guid: String, cellularAllowed: Bool = true) async throws -> FakeDownloadTransport.Started {
        dm.download(request(guid), cellularAllowed: cellularAllowed)
        await dm.waitForSettledOperations()
        return try fake.lastStart(of: guid)
    }

    private func complete(_ started: FakeDownloadTransport.Started, with error: Error) {
        dm.handleTaskCompleted(taskIdentifier: started.taskIdentifier, context: started.context,
                               requestURL: started.url, error: error)
    }

    // MARK: - The app's real background sessions

    /// A transfer started on a real background session outlives the test run, and the next launch lists it in
    /// the Downloading section as a nameless "Episode" (sim-verify found more than 40). Only the app, outside a
    /// test host, gets real sessions.
    func test_onlyTheAppOutsideATestHost_getsRealBackgroundSessions() {
        let directory = URL(fileURLWithPath: "/tmp/dm-sessions")
        let cases: [(directory: URL?, isTestHost: Bool, ephemeral: Bool)] = [
            (nil, false, false),        // the app
            (nil, true, true),          // the app launched as a test host, or a test's bare DownloadManager()
            (directory, false, true),   // a test's own directory
            (directory, true, true),
        ]
        for row in cases {
            XCTAssertEqual(DownloadManager.usesEphemeralSessions(downloadsDirectory: row.directory, isTestHost: row.isTestHost),
                           row.ephemeral, "directory: \(row.directory != nil), test host: \(row.isTestHost)")
        }
    }

    /// The manager's init asks that question with the process's own test-host flag, and nothing else builds the
    /// real transport: a literal `false` there would reopen the path above.
    func test_theManagerInit_asksWhetherThisProcessIsATestHost() throws {
        XCTAssertNotNil(NSClassFromString("XCTestCase"), "precondition: this run is a test host")
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Services/DownloadManager.swift")
        let source = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8), keepStrings: true))
        XCTAssertEqual(SourceScanning.indices(of: "URLSessionDownloadTransport(", in: Array(source)).count, 1,
                       "one construction of the real transport")
        XCTAssertEqual(SourceScanning.indices(of: "usesEphemeralSessions(downloadsDirectory: downloadsDirectory, isTestHost: Self.isTestHost)",
                                              in: Array(source)).count, 1,
                       "the init decides ephemeral from the directory and the test-host flag")
        XCTAssertEqual(SourceScanning.indices(of: #"isTestHost = NSClassFromString("XCTestCase") != nil"#, in: Array(source)).count, 1)
    }

    // MARK: - Identifiers

    func test_taskIdentifiers_areUniqueAcrossSessions_andNameTheirSession() {
        // Each URLSession numbers its tasks from 1, so the raw numbers collide.
        let any = DownloadTaskID.make(taskIdentifier: 1, session: .anyNetwork)
        let wifi = DownloadTaskID.make(taskIdentifier: 1, session: .wifiOnly)

        XCTAssertNotEqual(any, wifi)
        XCTAssertEqual(DownloadTaskID.session(of: any), .anyNetwork)
        XCTAssertEqual(DownloadTaskID.session(of: wifi), .wifiOnly)
        XCTAssertEqual(DownloadTaskID.sessionTaskIdentifier(of: any), 1)
        XCTAssertEqual(DownloadTaskID.sessionTaskIdentifier(of: wifi), 1)
    }

    func test_sessionKind_forIdentifier() {
        // The delegate reads the session from `configuration.identifier`: only our Wi-Fi identifier is the
        // Wi-Fi session. A nil identifier (URLSession.shared, the ephemeral test sessions) and a stranger's
        // identifier are the any-network session.
        let cases: [(identifier: String?, kind: DownloadSessionKind)] = [
            (DownloadManager.wifiOnlySessionIdentifier, .wifiOnly),
            (DownloadManager.backgroundSessionIdentifier, .anyNetwork),
            (nil, .anyNetwork),
            ("com.example.someone.else", .anyNetwork),
        ]
        for (identifier, kind) in cases {
            XCTAssertEqual(DownloadManager.sessionKind(forIdentifier: identifier), kind, identifier ?? "nil")
        }
    }

    func test_sessionIdentifier_roundTripsThroughSessionKind() {
        let kinds: [DownloadSessionKind] = [.anyNetwork, .wifiOnly]
        for kind in kinds {
            XCTAssertEqual(DownloadManager.sessionKind(forIdentifier: DownloadManager.sessionIdentifier(for: kind)), kind,
                           "\(kind)")
        }
        XCTAssertEqual(Set(kinds.map { DownloadManager.sessionIdentifier(for: $0) }).count, 2,
                       "each kind has its own session identifier")
    }

    func test_aDelegateCallback_isMatchedToTheDownloadOnTheSessionItCameFrom() async throws {
        // A real task from a session with no identifier (URLSession.shared) is the any-network session, so
        // its callbacks reach the any-network download that has the same session-local number and not the
        // Wi-Fi download that has it too. (A real Wi-Fi session can't be built here: it would need the app's
        // background identifier, so the identifier-to-kind half is covered by the table above.)
        let task = URLSession.shared.downloadTask(with: URL(string: "https://m.example/real.mp3")!)
        defer { task.cancel() }
        fake.numberNextTask(task.taskIdentifier, on: .anyNetwork)
        fake.numberNextTask(task.taskIdentifier, on: .wifiOnly)
        let any = try await start("any")
        let wifi = try await start("wifi", cellularAllowed: false)

        task.taskDescription = try any.context.taskDescription()
        dm.urlSession(URLSession.shared, downloadTask: task, didWriteData: 10, totalBytesWritten: 10, totalBytesExpectedToWrite: 20)
        task.taskDescription = try wifi.context.taskDescription()
        dm.urlSession(URLSession.shared, downloadTask: task, didWriteData: 10, totalBytesWritten: 10, totalBytesExpectedToWrite: 20)

        XCTAssertEqual(dm.activeDownloads["any"]?.bytesWritten, 10)
        XCTAssertEqual(dm.activeDownloads["wifi"]?.bytesWritten, 0,
                       "a callback from the any-network session is not the Wi-Fi download's")
    }

    // MARK: - Starting

    func test_download_startsOnTheSessionCellularAllows() async throws {
        let any = try await start("any")
        let wifi = try await start("wifi", cellularAllowed: false)

        XCTAssertEqual(any.session, .anyNetwork)
        XCTAssertEqual(wifi.session, .wifiOnly)
        XCTAssertEqual(any.context.guid, "any")
        XCTAssertEqual(dm.activeDownloads["any"]?.session, .anyNetwork)
        XCTAssertEqual(dm.activeDownloads["wifi"]?.session, .wifiOnly)
        XCTAssertEqual(dm.record(for: "wifi")?.cellularAllowed, false)
        XCTAssertEqual(dm.record(for: "any")?.cellularAllowed, true)
    }

    func test_start_thatThrows_failsTheDownloadWithItsReason() async throws {
        fake.startError = URLError(.notConnectedToInternet)

        dm.download(request("x"), cellularAllowed: true)
        await dm.waitForSettledOperations()

        XCTAssertEqual(dm.activeDownloads["x"]?.status, .failed)
        XCTAssertEqual(dm.activeDownloads["x"]?.failure, .noConnection)
        XCTAssertEqual(dm.record(for: "x")?.failure, .noConnection)
    }

    /// P3 is decided by the request (`DownloadRequest.privacyMode`, which comes from the episode's own setting or the
    /// global one): the transport is handed the stripped URL with it on and the feed's URL with it off, and the
    /// record keeps the URL as the feed gave it either way, so a restart strips the same way.
    func test_theTransportIsHandedTheP3StrippedURL_onlyWhenPrivacyModeIsOn() async throws {
        let tracked = "https://dts.podtrac.com/redirect.mp3/cdn.example.com/episodes/ep1.mp3"
        let stripped = "https://cdn.example.com/episodes/ep1.mp3"
        let plain = "https://cdn.example.com/episodes/plain.mp3"
        let cases: [(name: String, url: String, requestP3: Bool?, itemP3: Bool, sent: String, privacyMode: Bool)] = [
            ("p3 on",                        tracked, true,  false, stripped, true),
            ("p3 off",                       tracked, false, true,  tracked,  false),
            ("the item's own setting, on",   tracked, nil,   true,  stripped, true),
            ("the item's own setting, off",  tracked, nil,   false, tracked,  false),
            ("p3 on, nothing to strip",      plain,   true,  false, plain,    true),
        ]
        for (index, c) in cases.enumerated() {
            let guid = "p3-\(index)"
            var item = QueueItem(id: guid, title: guid, podcastTitle: "P", audioUrl: c.url, artworkUrl: nil,
                                 durationSeconds: nil, podcastUrl: "", pubDate: nil)
            item.privacyMode = c.itemP3

            dm.download(DownloadRequest(queueItem: item, privacyMode: c.requestP3))
            await dm.waitForSettledOperations()

            let started = try fake.lastStart(of: guid)
            XCTAssertEqual(started.url.absoluteString, c.sent, c.name)
            XCTAssertEqual(started.context.originalAudioURL, c.url, "\(c.name): the context names the feed's URL")
            XCTAssertEqual(dm.record(for: guid)?.audioUrl, c.url, "\(c.name): the record keeps the feed's URL")
            XCTAssertEqual(dm.record(for: guid)?.privacyMode, c.privacyMode, c.name)
        }
    }

    // MARK: - Two sessions, one number

    func test_aTaskCompletingOnOneSession_failsOnlyThatSessionsDownload() async throws {
        let any = try await start("any")
        let wifi = try await start("wifi", cellularAllowed: false)
        XCTAssertEqual(DownloadTaskID.sessionTaskIdentifier(of: any.taskIdentifier),
                       DownloadTaskID.sessionTaskIdentifier(of: wifi.taskIdentifier),
                       "precondition: both sessions numbered their first task 1, as URLSession does")

        complete(wifi, with: URLError(.timedOut))

        XCTAssertEqual(dm.activeDownloads["wifi"]?.status, .failed)
        XCTAssertEqual(dm.activeDownloads["wifi"]?.failure, .timedOut)
        XCTAssertEqual(dm.activeDownloads["any"]?.status, .downloading,
                       "a callback for wifi task 1 must not fail any-network task 1")
    }

    func test_aRetiredTaskOnOneSession_doesNotSilenceTheOther() async throws {
        let any = try await start("any")
        let wifi = try await start("wifi", cellularAllowed: false)

        dm.cancelDownload(guid: "any")
        dm.handleTaskProgress(taskIdentifier: wifi.taskIdentifier, context: wifi.context, written: 5, expected: 10)

        XCTAssertEqual(fake.cancelled, [any.taskIdentifier], "cancel names the exact task, never a GUID")
        XCTAssertEqual(dm.activeDownloads["wifi"]?.bytesWritten, 5,
                       "retiring any-network task 1 must not retire wifi task 1")
    }

    func test_theFirstSessionsCallbacks_stillReachItsDownload_afterTheOtherSessionStartsItsOwnTaskOne() async throws {
        // Both sessions hand out 1 first. If the wifi task overwrote any-network task 1's token, every
        // later callback for the any-network download would be dropped and its row would sit at Downloading.
        let any = try await start("any")
        _ = try await start("wifi", cellularAllowed: false)

        dm.handleTaskProgress(taskIdentifier: any.taskIdentifier, context: any.context, written: 7, expected: 10)
        XCTAssertEqual(dm.activeDownloads["any"]?.bytesWritten, 7)

        complete(any, with: URLError(.notConnectedToInternet))

        XCTAssertEqual(dm.activeDownloads["any"]?.failure, .noConnection)
        XCTAssertEqual(dm.activeDownloads["wifi"]?.status, .downloading)
    }

    // MARK: - Failure reasons

    func test_taskCompleted_recordsTheReasonOnTheRowAndTheRecord() async throws {
        let cases: [(guid: String, error: Error, reason: DownloadFailureReason)] = [
            ("a", URLError(.notConnectedToInternet), .noConnection),
            ("b", URLError(.timedOut), .timedOut),
            ("c", URLError(.badServerResponse), .other),
        ]
        for testCase in cases {
            let started = try await start(testCase.guid)

            complete(started, with: testCase.error)

            XCTAssertEqual(dm.activeDownloads[testCase.guid]?.status, .failed, testCase.guid)
            XCTAssertEqual(dm.activeDownloads[testCase.guid]?.failure, testCase.reason, testCase.guid)
            XCTAssertEqual(dm.record(for: testCase.guid)?.failure, testCase.reason,
                           "\(testCase.guid): the reason survives a relaunch")
        }
    }

    func test_taskCompleted_forACancelledDownload_isNotAFailure() async throws {
        let started = try await start("c")
        dm.cancelDownload(guid: "c")

        // Cancelling retires the task first, so URLSession's cancellation callback is dropped.
        complete(started, with: URLError(.cancelled))

        XCTAssertNil(dm.activeDownloads["c"], "our own cancel must not come back as a Failed row")
        XCTAssertNil(dm.record(for: "c")?.failure)
        XCTAssertEqual(fake.cancelled, [started.taskIdentifier])
    }

    func test_aCancellationTheAppDidNotAskFor_isShownAsInterrupted() async throws {
        // A force-quit (or the system) cancels background tasks; the callback reaches the next launch.
        // Pause, cancel and Download Now retire their task first, so any cancel that gets this far is not ours.
        let forceQuit = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled, userInfo: [
            NSURLErrorBackgroundTaskCancelledReasonKey: NSURLErrorCancelledReasonUserForceQuitApplication])
        let errors: [(guid: String, error: Error)] = [("plain", URLError(.cancelled)), ("quit", forceQuit)]
        for (guid, error) in errors {
            let started = try await start(guid)

            complete(started, with: error)

            XCTAssertEqual(dm.activeDownloads[guid]?.status, .failed, guid)
            XCTAssertEqual(dm.activeDownloads[guid]?.failure, .interrupted, guid)
        }
    }

    func test_taskCompleted_afterARelaunch_withNothingTracked_surfacesTheFailure() {
        let context = DownloadTaskSourceContext(guid: "r", podcastURL: nil, originalAudioURL: "https://m.example/r.mp3")
        let id = DownloadTaskID.make(taskIdentifier: 7, session: .anyNetwork)

        dm.handleTaskCompleted(taskIdentifier: id, context: context,
                               requestURL: URL(string: "https://m.example/r.mp3"), error: URLError(.timedOut))

        XCTAssertEqual(dm.activeDownloads["r"]?.status, .failed,
                       "a failure delivered before anything is tracked must still have a row to show")
        XCTAssertEqual(dm.activeDownloads["r"]?.failure, .timedOut)
    }

    func test_taskCompleted_forATrackedTaskWithNoRequestURL_stillReleasesItsToken() async throws {
        // A task recreated from resume data may report no request. The row must fail AND the token go,
        // or Retry and a fresh Download would both be refused until the next launch.
        let started = try await start("n")

        dm.handleTaskCompleted(taskIdentifier: started.taskIdentifier, context: started.context,
                               requestURL: nil, error: URLError(.timedOut))
        XCTAssertEqual(dm.activeDownloads["n"]?.status, .failed)

        dm.download(request("n"))
        await dm.waitForSettledOperations()

        XCTAssertEqual(fake.started.filter { $0.context.guid == "n" }.count, 2,
                       "the failed download can start again, so its token was released")
        XCTAssertEqual(dm.activeDownloads["n"]?.status, .downloading)
    }

    func test_taskFinished_withARefusedStatus_failsWithTheStatus_andLeavesNoStagedFile() async throws {
        let started = try await start("h")

        dm.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                              location: try DownloadTestFiles.episodeFile(), responseStatus: 404, requestURL: started.url)
        await dm.waitForSettledOperations()

        XCTAssertEqual(dm.activeDownloads["h"]?.status, .failed)
        XCTAssertEqual(dm.activeDownloads["h"]?.failure, .serverRefused(statusCode: 404))
        XCTAssertEqual(dm.record(for: "h")?.failure, .serverRefused(statusCode: 404))
        XCTAssertFalse(dm.isDownloaded("h"))
        let staged = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
            .filter { $0.hasPrefix(".download-stage-") }
        XCTAssertEqual(staged, [], "a refused download's staged bytes are discarded")
    }

    func test_taskProgress_fillsTheByteCounts() async throws {
        let started = try await start("p")

        dm.handleTaskProgress(taskIdentifier: started.taskIdentifier, context: started.context, written: 50, expected: 200)

        XCTAssertEqual(dm.activeDownloads["p"]?.bytesWritten, 50)
        XCTAssertEqual(dm.activeDownloads["p"]?.bytesExpected, 200)
        XCTAssertEqual(dm.activeDownloads["p"]?.progress ?? 0, 0.25, accuracy: 0.001)
    }

    // MARK: - The background-event handshake, per session

    func test_completionHandlers_areKeptPerSession() {
        let anyCalls = CallCounter()
        let wifiCalls = CallCounter()
        DownloadManager.handleBackgroundSessionEvents(identifier: DownloadManager.backgroundSessionIdentifier) { anyCalls.count += 1 }
        DownloadManager.handleBackgroundSessionEvents(identifier: DownloadManager.wifiOnlySessionIdentifier) { wifiCalls.count += 1 }

        dm.completeBackgroundEvents(forSessionIdentifier: DownloadManager.wifiOnlySessionIdentifier)
        XCTAssertEqual(wifiCalls.count, 1)
        XCTAssertEqual(anyCalls.count, 0, "one session finishing must not release the other session's handler")

        dm.completeBackgroundEvents(forSessionIdentifier: DownloadManager.backgroundSessionIdentifier)
        dm.completeBackgroundEvents(forSessionIdentifier: DownloadManager.wifiOnlySessionIdentifier)
        XCTAssertEqual(anyCalls.count, 1)
        XCTAssertEqual(wifiCalls.count, 1, "a handler is called once")
    }

    func test_aHandlerParkedBeforeTheManager_isClaimedForItsOwnSession() async throws {
        DownloadManager.current = nil
        let wifiCalls = CallCounter()
        DownloadManager.handleBackgroundSessionEvents(identifier: DownloadManager.wifiOnlySessionIdentifier) { wifiCalls.count += 1 }
        XCTAssertNil(DownloadManager.pendingBackgroundSessionCompletionHandler,
                     "a wifi handler must not occupy the any-network slot")
        XCTAssertEqual(wifiCalls.count, 0, "parked, not completed: the Wi-Fi session is one we own")

        let laterDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-transport-later-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: laterDir) }
        let later = DownloadManager(downloadsDirectory: laterDir, transport: FakeDownloadTransport())

        XCTAssertTrue(DownloadManager.pendingBackgroundSessionCompletionHandlers.isEmpty, "claimed, not left behind")
        later.completeBackgroundEvents(forSessionIdentifier: DownloadManager.wifiOnlySessionIdentifier)
        XCTAssertEqual(wifiCalls.count, 1)
        // Let its launch repair and record writes finish before tearDown removes the directory under them.
        try await later.waitUntilReady()
        await later.waitForRecordWrites()
        await later.waitForSettledOperations()
    }

    // MARK: - The handler belongs to a batch of events

    /// The latch used to outlive its batch: once one wake's events were delivered, a later wake of the same process
    /// found it still set and was told it was done before its own events had arrived.
    func test_aLaterWakesHandler_isNotReleasedBeforeItsOwnEventsAreDelivered() {
        let first = CallCounter()
        let second = CallCounter()
        let id = DownloadManager.backgroundSessionIdentifier
        DownloadManager.handleBackgroundSessionEvents(identifier: id) { first.count += 1 }
        dm.completeBackgroundEvents(forSessionIdentifier: id)
        XCTAssertEqual(first.count, 1, "precondition: the first wake finished")

        DownloadManager.handleBackgroundSessionEvents(identifier: id) { second.count += 1 }

        XCTAssertEqual(second.count, 0, "this wake's events have not been delivered: iOS must not be told it is done")
        dm.completeBackgroundEvents(forSessionIdentifier: id)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(first.count, 1, "and the first handler is not called again")
    }

    /// Starting a download is not a batch of events. One started after the events were delivered but before the
    /// finalizations settled used to clear the latch, and the handler was then held until another batch arrived.
    func test_aDownloadStartedWhileFinalizing_doesNotStrandTheHandler() async throws {
        let first = try await start("a")
        let calls = CallCounter()
        DownloadManager.handleBackgroundSessionEvents(identifier: DownloadManager.backgroundSessionIdentifier) { calls.count += 1 }
        let reached = expectation(description: "the finished download is committed, not yet published")
        let gate = DownloadTestGate()
        dm.beforePublishingCommittedDownload = { _, _ in reached.fulfill(); await gate.wait() }
        dm.handleTaskFinished(taskIdentifier: first.taskIdentifier, context: first.context,
                              location: try DownloadTestFiles.episodeFile(), responseStatus: 200, requestURL: first.url)
        dm.completeBackgroundEvents(forSessionIdentifier: DownloadManager.backgroundSessionIdentifier)
        await fulfillment(of: [reached], timeout: 5)
        XCTAssertEqual(calls.count, 0, "precondition: the events are delivered and a finalization is still in flight")

        // A background refresh starts another download in the meantime.
        dm.download(request("b"))
        var polls = 0
        while !fake.started.contains(where: { $0.context.guid == "b" }), polls < 2_000 { polls += 1; await Task.yield() }
        XCTAssertTrue(fake.started.contains { $0.context.guid == "b" }, "precondition: the second download really started")
        await gate.open()
        await dm.waitForSettledOperations()

        XCTAssertEqual(calls.count, 1, "the handler is released when the finalization settles, whatever was started meanwhile")
    }

    /// The cases the latch must tell apart. A handler normally comes first; at a background launch the first batch can
    /// be delivered before the app delegate hands over its handler; and a process that has been alive for a while
    /// must not let an old delivery release a later wake's handler.
    func test_backgroundEventLatch_releasesAHandlerOnlyForItsOwnBatch() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let late = t0.addingTimeInterval(BackgroundEventLatch.earlyDeliveryWindow + 1)
        let soon = t0.addingTimeInterval(1)
        typealias Step = (BackgroundEventLatch) -> BackgroundEventLatch
        func arrives(_ at: Date) -> Step { { var l = $0; l.handlerArrived(at: at); return l } }
        func delivered(_ at: Date, handler: Bool) -> Step { { var l = $0; l.eventsDelivered(at: at, handlerWaiting: handler); return l } }
        let released: Step = { var l = $0; l.handlerReleased(); return l }
        let rows: [(name: String, steps: [Step], isDelivered: Bool)] = [
            ("handler first, then its events", [arrives(t0), delivered(soon, handler: true)], true),
            ("handler first, events not yet", [arrives(t0)], false),
            ("first batch before any handler, handler follows closely", [delivered(t0, handler: false), arrives(soon)], true),
            ("first batch before any handler, handler follows much later", [delivered(t0, handler: false), arrives(late)], false),
            ("a second wake's handler after the first was released", [arrives(t0), delivered(soon, handler: true), released, arrives(soon)], false),
            ("a second wake's events after the first were released", [arrives(t0), delivered(soon, handler: true), released, arrives(soon), delivered(soon, handler: true)], true),
            ("a later batch with no handler is not a launch", [arrives(t0), delivered(t0, handler: true), released, delivered(t0, handler: false), arrives(soon)], false),
            ("a second handler chained onto a delivered batch", [arrives(t0), delivered(t0, handler: true), arrives(soon)], true),
            ("a handler with no events yet, twice", [arrives(t0), arrives(soon)], false),
        ]
        for row in rows {
            let latch = row.steps.reduce(BackgroundEventLatch()) { $1($0) }
            XCTAssertEqual(latch.isDelivered, row.isDelivered, row.name)
        }
    }

    /// A first batch delivered long ago (a foreground launch's queued events) is not a launch's inversion: the next
    /// background wake's handler waits for its own events.
    func test_aFirstBatchDeliveredLongAgo_doesNotReleaseALaterWakesHandler() {
        var now = Date(timeIntervalSince1970: 5_000)
        dm.clock = { now }
        let calls = CallCounter()
        let id = DownloadManager.backgroundSessionIdentifier
        dm.completeBackgroundEvents(forSessionIdentifier: id)   // delivered with no handler: the process's first batch
        now = now.addingTimeInterval(BackgroundEventLatch.earlyDeliveryWindow + 1)

        DownloadManager.handleBackgroundSessionEvents(identifier: id) { calls.count += 1 }
        XCTAssertEqual(calls.count, 0, "the old delivery is not this wake's")
        dm.completeBackgroundEvents(forSessionIdentifier: id)
        XCTAssertEqual(calls.count, 1)
    }

    func test_taskFinished_holdsOnlyItsOwnSessionsHandler_untilItsFinalizationSettles() async throws {
        let wifi = try await start("w", cellularAllowed: false)
        let anyCalls = CallCounter()
        let wifiCalls = CallCounter()
        DownloadManager.handleBackgroundSessionEvents(identifier: DownloadManager.backgroundSessionIdentifier) { anyCalls.count += 1 }
        DownloadManager.handleBackgroundSessionEvents(identifier: DownloadManager.wifiOnlySessionIdentifier) { wifiCalls.count += 1 }
        let reached = expectation(description: "wifi download committed, not yet published")
        let gate = DownloadTestGate()
        dm.beforePublishingCommittedDownload = { _, _ in reached.fulfill(); await gate.wait() }

        dm.handleTaskFinished(taskIdentifier: wifi.taskIdentifier, context: wifi.context,
                              location: try DownloadTestFiles.episodeFile(), responseStatus: 200, requestURL: wifi.url)
        dm.completeBackgroundEvents(forSessionIdentifier: DownloadManager.wifiOnlySessionIdentifier)
        dm.completeBackgroundEvents(forSessionIdentifier: DownloadManager.backgroundSessionIdentifier)

        XCTAssertEqual(anyCalls.count, 1, "the any-network session had nothing left to finalize")
        XCTAssertEqual(wifiCalls.count, 0, "the wifi handler waits for the wifi download to be committed")
        await fulfillment(of: [reached], timeout: 2)
        XCTAssertEqual(wifiCalls.count, 0)

        await gate.open()
        await dm.waitForSettledOperations()
        XCTAssertEqual(wifiCalls.count, 1)
        XCTAssertTrue(dm.isDownloaded("w"))
        XCTAssertNil(dm.activeDownloads["w"])
    }
}

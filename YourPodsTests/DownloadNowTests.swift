// YourPodsTests/DownloadNowTests.swift
import XCTest
@testable import YourPods

/// Download Now and the protected-feed wait. A manager starts its transfers
/// in a task behind `waitUntilReady()`, so a test settles it before it reads the fake.
@MainActor
final class DownloadNowTests: XCTestCase {

    private var tempDir: URL!
    private var managers: [DownloadManager] = []

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-now-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for manager in managers {   // drain before the directory goes
            await manager.waitForRecordWrites()
            await manager.waitForSettledOperations()
        }
        managers = []
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    /// A ready manager over `directory`, with launch rehydration settled: a request is decided once it has finished.
    private func makeManager(transport: FakeDownloadTransport = FakeDownloadTransport(),
                             directory: URL? = nil) async throws -> DownloadManager {
        let manager = DownloadManager(downloadsDirectory: directory ?? tempDir, transport: transport)
        managers.append(manager)
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()
        return manager
    }

    private func request(_ guid: String, feed: String = "") -> DownloadRequest {
        DownloadRequest(queueItem: QueueItem(id: guid, title: guid, podcastTitle: "P",
                                             audioUrl: "https://p.example/\(guid).mp3", artworkUrl: nil,
                                             durationSeconds: nil, podcastUrl: feed, pubDate: nil))
    }

    /// A background download on the Wi-Fi-only session: `cellularAllowed: false`.
    private func waitingBackgroundDownload(_ guid: String) async throws
        -> (DownloadManager, FakeDownloadTransport, FakeDownloadTransport.Started) {
        let fake = FakeDownloadTransport()
        let dm = try await makeManager(transport: fake)
        dm.download(request(guid), cellularAllowed: false)
        await dm.waitForSettledOperations()
        return (dm, fake, try fake.lastStart(of: guid))
    }

    /// Counts the protected-feed transfers a manager actually starts; each one then fails, so nothing stays running.
    private func countProtectedStarts(on dm: DownloadManager, feed: String) -> TestBox<Int> {
        let started = TestBox(0)
        dm.authHeaderResolver = { $0 == feed ? "Basic cA==" : nil }
        dm.protectedDownloader = { _ in
            await MainActor.run { started.value += 1 }
            throw URLError(.notConnectedToInternet)
        }
        return started
    }

    /// Writes a `_pending.json` by hand, as an older build (no `cellularAllowed` key) or this one would have.
    private func writePending(in directory: URL, guid: String, feed: String, cellularAllowed: Bool?) throws {
        var entry: [String: Any] = ["audioUrl": "https://p.example/\(guid).mp3", "podcastUrl": feed, "privacyMode": false]
        if let cellularAllowed { entry["cellularAllowed"] = cellularAllowed }
        let data = try JSONSerialization.data(withJSONObject: [guid: entry])
        try data.write(to: directory.appendingPathComponent("_pending.json"))
    }

    func test_downloadNow_movesAWaitingDownloadToTheAnyNetworkSession() async throws {
        let (dm, fake, waitingTask) = try await waitingBackgroundDownload("w")
        fake.started.removeAll()

        await dm.downloadNow(guid: "w")
        await dm.waitForSettledOperations()

        XCTAssertEqual(fake.cancelledProducingData, [waitingTask.taskIdentifier])
        XCTAssertEqual(fake.started.map(\.session), [.anyNetwork], "no resume data: start fresh on the any-network session")
        XCTAssertEqual(dm.activeDownloads["w"]?.session, .anyNetwork)
        XCTAssertEqual(dm.activeDownloads["w"]?.status, .downloading, "Download Now is neither a failure nor a pause")
        XCTAssertEqual(dm.record(for: "w")?.cellularAllowed, true)
    }

    func test_downloadNow_withResumeData_resumesOnTheAnyNetworkSession() async throws {
        let (dm, fake, _) = try await waitingBackgroundDownload("r")
        fake.resumeDataToReturn["r"] = Data("partial".utf8)
        fake.started.removeAll()

        await dm.downloadNow(guid: "r")
        await dm.waitForSettledOperations()

        XCTAssertEqual(fake.resumed.map(\.session), [.anyNetwork])
        XCTAssertTrue(fake.started.isEmpty, "with resume data the download continues; it does not start over")
    }

    /// URLSession delivers the old task's cancellation to `didCompleteWithError`, either while the cancel call is
    /// still working or a moment after it returns. Download Now retires the task first, so the callback is dropped
    /// and the download it restarted is neither a failure nor interrupted (compare `pause`'s test in
    /// `DownloadControlsTests`).
    func test_downloadNow_retiresTheTaskFirst_soTheCancellationCallbackIsNotAFailure() async throws {
        for arrivesWhileCancelling in [true, false] {
            let guid = arrivesWhileCancelling ? "during" : "after"
            let (dm, fake, waitingTask) = try await waitingBackgroundDownload(guid)
            let deliver = {
                dm.handleTaskCompleted(taskIdentifier: waitingTask.taskIdentifier, context: waitingTask.context,
                                       requestURL: waitingTask.url, error: URLError(.cancelled))
            }
            if arrivesWhileCancelling { fake.whileCancellingForResumeData = { _ in deliver() } }

            await dm.downloadNow(guid: guid)
            if !arrivesWhileCancelling { deliver() }
            fake.whileCancellingForResumeData = nil
            await dm.waitForSettledOperations()

            XCTAssertEqual(dm.activeDownloads[guid]?.status, .downloading, "\(guid): Download Now must not mark the download Failed")
            XCTAssertNil(dm.activeDownloads[guid]?.failure, guid)
            XCTAssertNil(dm.record(for: guid)?.failure, guid)
            XCTAssertEqual(dm.activeDownloads[guid]?.session, .anyNetwork, guid)
            XCTAssertEqual(fake.started.filter { $0.context.guid == guid }.map(\.session), [.wifiOnly, .anyNetwork],
                           "\(guid): one start on each session, and nothing restarted by the callback")
        }
    }

    /// A row appears a turn before its task exists (`canPause` has the same rule). Download Now has nothing to
    /// move yet, so it must not change the record either: the task would still be on the Wi-Fi-only session.
    func test_downloadNow_beforeTheTaskRegisters_changesNothing() async throws {
        let fake = FakeDownloadTransport()
        let dm = try await makeManager(transport: fake)
        dm.download(request("early"), cellularAllowed: false)   // the row exists; its task is created a turn later

        await dm.downloadNow(guid: "early")

        XCTAssertEqual(dm.record(for: "early")?.cellularAllowed, false, "nothing moved, so the record still names the Wi-Fi-only session")
        await dm.waitForSettledOperations()
        XCTAssertTrue(fake.cancelledProducingData.isEmpty)
        XCTAssertEqual(fake.started.map(\.session), [.wifiOnly])
    }

    func test_downloadNow_onADownloadAlreadyOnTheAnyNetworkSession_doesNothing() async throws {
        let fake = FakeDownloadTransport()
        let dm = try await makeManager(transport: fake)
        dm.download(request("any"))
        await dm.waitForSettledOperations()
        fake.started.removeAll()

        await dm.downloadNow(guid: "any")
        await dm.waitForSettledOperations()

        XCTAssertTrue(fake.cancelledProducingData.isEmpty, "a running any-network task is left alone")
        XCTAssertTrue(fake.started.isEmpty)
        XCTAssertEqual(dm.activeDownloads["any"]?.session, .anyNetwork)
    }

    func test_protectedDownload_waitsOnCellular_andStartsWhenTheNetworkAllows() async throws {
        let feed = "https://protected.p.example/feed-\(UUID().uuidString)"
        let dm = try await makeManager()
        let monitor = MockNetworkMonitor(isExpensive: true)
        dm.networkMonitor = monitor
        dm.authHeaderResolver = { $0 == feed ? "Basic cA==" : nil }
        let started = TestBox(0)
        dm.protectedDownloader = { _ in
            await MainActor.run { started.value += 1 }
            throw URLError(.notConnectedToInternet)
        }

        dm.download(request("pw", feed: feed), cellularAllowed: false)
        await dm.waitForSettledOperations()

        XCTAssertEqual(started.value, 0, "a protected download that must wait for Wi-Fi does not start on cellular")
        XCTAssertEqual(dm.activeDownloads["pw"]?.status, .waitingForWiFi)
        XCTAssertEqual(dm.activeDownloads["pw"]?.isProtected, true)

        monitor.isExpensive = false
        dm.resumePendingProtectedDownloads()
        await dm.waitForSettledOperations()

        XCTAssertEqual(started.value, 1, "on Wi-Fi the held download starts")
    }

    /// A protected download that may not use cellular waits whenever the network is not Wi-Fi: expensive, or
    /// offline. It starts only on a network that is connected and not expensive.
    func test_protectedDownload_wifiOnly_startsOnlyOnAConnectedNonExpensiveNetwork() async throws {
        typealias Case = (isExpensive: Bool, isConnected: Bool, expectedStarts: Int, expectedHold: Bool)
        let cases: [Case] = [
            (true, true, 0, true),
            (false, false, 0, true),
            (false, true, 1, false),
        ]
        for (index, testCase) in cases.enumerated() {
            let directory = tempDir.appendingPathComponent("case-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let feed = "https://protected.p.example/feed-\(UUID().uuidString)"
            let dm = try await makeManager(directory: directory)
            dm.networkMonitor = MockNetworkMonitor(isExpensive: testCase.isExpensive, isConnected: testCase.isConnected)
            let started = countProtectedStarts(on: dm, feed: feed)

            dm.download(request("pt\(index)", feed: feed), cellularAllowed: false)
            await dm.waitForSettledOperations()

            let label = "case \(index): expensive=\(testCase.isExpensive) connected=\(testCase.isConnected)"
            XCTAssertEqual(started.value, testCase.expectedStarts, label)
            XCTAssertEqual(dm.activeDownloads["pt\(index)"]?.status == .waitingForWiFi, testCase.expectedHold, label)
        }
    }

    /// A protected download that may use cellular never waits, on any network.
    func test_protectedDownload_withCellularAllowed_neverWaits() async throws {
        let feed = "https://protected.p.example/feed-\(UUID().uuidString)"
        let dm = try await makeManager()
        dm.networkMonitor = MockNetworkMonitor(isExpensive: true)
        let started = countProtectedStarts(on: dm, feed: feed)

        dm.download(request("pc", feed: feed), cellularAllowed: true)
        await dm.waitForSettledOperations()

        XCTAssertEqual(started.value, 1)
        XCTAssertNotEqual(dm.activeDownloads["pc"]?.status, .waitingForWiFi)
    }

    /// The hold is a pending entry the app resumes from the feed URL. With no feed URL there is nothing to
    /// resume from, so a hold would strand the row for good: that download starts as it always did.
    func test_protectedDownload_withoutAFeedURL_isNotHeld() async throws {
        let dm = try await makeManager()
        dm.networkMonitor = MockNetworkMonitor(isExpensive: true)
        let started = TestBox(0)
        dm.protectedDownloader = { _ in
            await MainActor.run { started.value += 1 }
            throw URLError(.notConnectedToInternet)
        }
        var item = QueueItem(id: "pn0", title: "pn0", podcastTitle: "P", audioUrl: "https://p.example/pn0.mp3",
                             artworkUrl: nil, durationSeconds: nil, podcastUrl: "", pubDate: nil)
        item.authHeaders = ["Authorization": "Basic cA=="]

        dm.download(DownloadRequest(queueItem: item), cellularAllowed: false)
        await dm.waitForSettledOperations()

        XCTAssertEqual(started.value, 1)
        XCTAssertNotEqual(dm.activeDownloads["pn0"]?.status, .waitingForWiFi)
    }

    func test_downloadNow_startsAHeldProtectedDownloadOnCellular() async throws {
        let feed = "https://protected.p.example/feed-\(UUID().uuidString)"
        let dm = try await makeManager()
        dm.networkMonitor = MockNetworkMonitor(isExpensive: true)
        dm.authHeaderResolver = { $0 == feed ? "Basic cA==" : nil }
        let started = TestBox(0)
        dm.protectedDownloader = { _ in
            await MainActor.run { started.value += 1 }
            throw URLError(.notConnectedToInternet)
        }
        dm.download(request("pn", feed: feed), cellularAllowed: false)
        await dm.waitForSettledOperations()
        XCTAssertEqual(started.value, 0)

        await dm.downloadNow(guid: "pn")
        await dm.waitForSettledOperations()

        XCTAssertEqual(started.value, 1, "Download Now never waits for Wi-Fi")
        XCTAssertEqual(dm.record(for: "pn")?.cellularAllowed, true)
    }

    func test_aHeldProtectedDownload_staysHeldAcrossARelaunchOnCellular() async throws {
        let feed = "https://protected.p.example/feed-\(UUID().uuidString)"
        let first = try await makeManager()
        first.networkMonitor = MockNetworkMonitor(isExpensive: true)
        first.authHeaderResolver = { $0 == feed ? "Basic cA==" : nil }
        first.download(request("ph", feed: feed), cellularAllowed: false)
        await first.waitForSettledOperations()
        await first.waitForRecordWrites()

        // "The next launch": a second manager over the same directory reads the pending entry.
        let relaunched = try await makeManager()
        let started = TestBox(0)
        relaunched.authHeaderResolver = { $0 == feed ? "Basic cA==" : nil }
        relaunched.protectedDownloader = { _ in
            await MainActor.run { started.value += 1 }
            throw URLError(.notConnectedToInternet)
        }
        // Launch runs before YourPodsApp has created the network monitor: no monitor reads as "wait".
        relaunched.resumePendingProtectedDownloads()
        await relaunched.waitForSettledOperations()
        XCTAssertEqual(relaunched.activeDownloads["ph"]?.status, .waitingForWiFi)
        XCTAssertEqual(started.value, 0)

        relaunched.networkMonitor = MockNetworkMonitor(isExpensive: true)
        relaunched.resumePendingProtectedDownloads()   // the foreground call, still on cellular
        await relaunched.waitForSettledOperations()
        XCTAssertEqual(started.value, 0)
        XCTAssertEqual(relaunched.activeDownloads["ph"]?.status, .waitingForWiFi)
    }

    /// An entry written before `cellularAllowed` existed has no such key. It decodes, and it means "any network":
    /// nothing is held, and nothing is lost.
    func test_aPendingEntryFromAnOlderBuild_decodesAndStartsOnAnyNetwork() async throws {
        let feed = "https://protected.p.example/feed-\(UUID().uuidString)"
        try writePending(in: tempDir, guid: "po", feed: feed, cellularAllowed: nil)
        let dm = try await makeManager()
        dm.networkMonitor = MockNetworkMonitor(isExpensive: true)
        let started = countProtectedStarts(on: dm, feed: feed)

        dm.resumePendingProtectedDownloads()
        await dm.waitForSettledOperations()

        XCTAssertEqual(started.value, 1, "an old entry has no Wi-Fi restriction, even on cellular")
        XCTAssertNotEqual(dm.activeDownloads["po"]?.status, .waitingForWiFi)
    }

    /// The Mac has no cellular plan to protect in the app: nothing it holds, queues or marks is
    /// Waiting for Wi-Fi, whatever flag a caller passes and whatever network the Mac is on.
    func test_onMacOS_nothingWaitsForWiFi() async throws {
        let feed = "https://protected.p.example/feed-\(UUID().uuidString)"
        let fake = FakeDownloadTransport()
        let dm = try await makeManager(transport: fake)
        dm.platform = .macOS
        dm.networkMonitor = MockNetworkMonitor(isExpensive: true)
        let started = countProtectedStarts(on: dm, feed: feed)

        dm.download(request("mp", feed: feed), cellularAllowed: false)   // protected: would be held on an iPhone
        dm.download(request("mq"), cellularAllowed: false)               // public: would take the Wi-Fi-only session
        await dm.waitForSettledOperations()

        XCTAssertEqual(started.value, 1, "a protected download starts at once on a Mac")
        XCTAssertNotEqual(dm.activeDownloads["mp"]?.status, .waitingForWiFi)
        XCTAssertEqual(fake.started.map(\.session), [.anyNetwork], "every Mac download uses the any-network session")
        XCTAssertEqual(dm.activeDownloads["mq"]?.session, .anyNetwork)
    }

    /// The same pending entry that an iPhone holds starts on a Mac, with or without a network monitor.
    func test_aHeldPendingEntry_isHeldOnIOS_andStartsOnMacOS() async throws {
        typealias Case = (platform: DevicePlatform, expectedStarts: Int)
        let cases: [Case] = [(.iOS, 0), (.macOS, 1)]
        for (index, testCase) in cases.enumerated() {
            let directory = tempDir.appendingPathComponent("mac-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let feed = "https://protected.p.example/feed-\(UUID().uuidString)"
            try writePending(in: directory, guid: "pm\(index)", feed: feed, cellularAllowed: false)
            let dm = try await makeManager(directory: directory)
            dm.platform = testCase.platform
            let started = countProtectedStarts(on: dm, feed: feed)

            dm.resumePendingProtectedDownloads()   // no monitor yet, as at launch
            await dm.waitForSettledOperations()

            XCTAssertEqual(started.value, testCase.expectedStarts, "\(testCase.platform)")
            XCTAssertEqual(dm.activeDownloads["pm\(index)"]?.status == .waitingForWiFi, testCase.expectedStarts == 0,
                           "\(testCase.platform)")
        }
    }

    /// A held row is made before the manager knows the file is already on disk (launch resumes before readiness).
    /// When the foreground call finds the file, the row and the entry both go.
    func test_resumePending_dropsAHeldRowWhoseFileHasArrived() async throws {
        let feed = "https://protected.p.example/feed-\(UUID().uuidString)"
        let dm = try await makeManager()
        dm.networkMonitor = MockNetworkMonitor(isExpensive: true)
        dm.authHeaderResolver = { $0 == feed ? "Basic cA==" : nil }
        dm.download(request("pd", feed: feed), cellularAllowed: false)
        await dm.waitForSettledOperations()
        XCTAssertEqual(dm.activeDownloads["pd"]?.status, .waitingForWiFi)

        dm.downloadedFiles["pd"] = tempDir.appendingPathComponent("pd.mp3")
        await dm.resumePendingProtectedDownloads()?.value

        XCTAssertNil(dm.activeDownloads["pd"], "a downloaded episode is not Waiting for Wi-Fi")
        let pending = try Data(contentsOf: tempDir.appendingPathComponent("_pending.json"))
        let entries = try JSONDecoder().decode([String: DownloadsDirectoryTestSupport.PendingEntry].self, from: pending)
        XCTAssertNil(entries["pd"])
    }

    /// The foreground call must not clear the pending entry of a download that is running: that entry is
    /// what a crash resumes from.
    func test_resumePending_whileAProtectedDownloadIsInFlight_keepsItsPendingEntry() async throws {
        let feed = "https://protected.p.example/feed-\(UUID().uuidString)"
        let dm = try await makeManager()
        dm.authHeaderResolver = { $0 == feed ? "Basic cA==" : nil }
        // Parks until the transfer task is cancelled, with no sleep: iterating an AsyncStream ends on cancellation.
        let (parked, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        dm.protectedDownloader = { _ in
            for await _ in parked {}
            throw CancellationError()
        }
        dm.download(request("pf", feed: feed))

        dm.resumePendingProtectedDownloads()   // what coming to the front does

        let pending = try Data(contentsOf: tempDir.appendingPathComponent("_pending.json"))
        let entries = try JSONDecoder().decode([String: DownloadsDirectoryTestSupport.PendingEntry].self, from: pending)
        XCTAssertNotNil(entries["pf"], "a download that is still running must stay pending, or a crash loses it")
        dm.cancelDownload(guid: "pf")
        await dm.waitForSettledOperations()
    }
}

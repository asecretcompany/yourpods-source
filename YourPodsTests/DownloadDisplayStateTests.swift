// YourPodsTests/DownloadDisplayStateTests.swift
import XCTest
import Observation
import os
@testable import YourPods

/// What a Downloading row says.
@MainActor
final class DownloadDisplayStateTests: XCTestCase {

    private func task(_ status: DownloadStatus, bytes: Int64 = 0, session: DownloadSessionKind = .anyNetwork,
                      isProtected: Bool = false, failure: DownloadFailureReason? = nil) -> DownloadTask {
        DownloadTask(guid: "g", url: "", progress: bytes > 0 ? 0.5 : 0, status: status, bytesWritten: bytes,
                     bytesExpected: bytes > 0 ? bytes * 2 : 0, session: session, isProtected: isProtected,
                     failure: failure)
    }

    func test_make_coversEveryState() {
        let none = DownloadDisplayState.downloading(fraction: 0, bytesWritten: 0, bytesExpected: 0)
        // task, isExpensive, isConnected, platform, hasRecord, expected
        typealias Case = (DownloadTask, Bool, Bool, DevicePlatform, Bool, DownloadDisplayState)
        let cases: [Case] = [
            (task(.downloading, session: .wifiOnly), true, true, .iOS, true, .waitingForWiFi),
            (task(.downloading, session: .wifiOnly), false, false, .iOS, true, .waitingForWiFi),
            (task(.downloading, session: .wifiOnly), false, true, .iOS, true, .starting),
            (task(.downloading, session: .wifiOnly), true, true, .macOS, true, .starting),
            (task(.downloading), true, true, .iOS, true, .starting),
            (task(.downloading, bytes: 10, session: .wifiOnly), true, true, .iOS, true,
             .downloading(fraction: 0.5, bytesWritten: 10, bytesExpected: 20)),
            (task(.paused), false, true, .iOS, true, .paused),
            (task(.waitingForWiFi), true, true, .iOS, true, .waitingForWiFi),
            // A protected download waits through the stored status (a held pending entry) and only that: it runs in
            // the foreground, never on the Wi-Fi-only background session, and reports no bytes while it runs. A
            // running one therefore shows no total, not "Starting…" for the whole of its run.
            (task(.waitingForWiFi, isProtected: true), true, true, .iOS, true, .waitingForWiFi),
            (task(.downloading, session: .wifiOnly, isProtected: true), true, true, .iOS, true, none),
            (task(.downloading, session: .wifiOnly, isProtected: true), false, false, .iOS, true, none),
            (task(.downloading, isProtected: true), false, true, .iOS, true, none),
            (task(.downloading, isProtected: true), false, true, .macOS, true, none),
            // A live task with no record (one an older build started, found again at launch) is running, not about
            // to start: it shows no total rather than a "Starting…" that never changes.
            (task(.downloading), false, true, .iOS, false, none),
            (task(.downloading, session: .wifiOnly), false, true, .iOS, false, none),
            (task(.downloading, session: .wifiOnly), true, true, .iOS, false, .waitingForWiFi),
            (task(.downloading, bytes: 10), false, true, .iOS, false,
             .downloading(fraction: 0.5, bytesWritten: 10, bytesExpected: 20)),
            (task(.paused), false, true, .iOS, false, .paused),
            (task(.failed, failure: .timedOut), false, true, .iOS, true, .failed(.timedOut)),
            (task(.failed), false, true, .iOS, true, .failed(.other)),
        ]
        for (index, (task, expensive, connected, platform, hasRecord, expected)) in cases.enumerated() {
            XCTAssertEqual(DownloadDisplayState.make(task: task, isExpensive: expensive, isConnected: connected,
                                                     platform: platform, hasRecord: hasRecord), expected, "case \(index)")
        }
    }

    /// A button that does nothing is worse than no button. `retry` and `resume` both need the download's
    /// record (their guards read it), so a row without one offers Remove or Cancel and nothing that
    /// would silently no-op. A protected download cannot pause.
    func test_controls_perStateAndWhatTheManagerCanDo() {
        let downloading = DownloadDisplayState.downloading(fraction: 0.5, bytesWritten: 10, bytesExpected: 20)
        typealias Case = (DownloadDisplayState, Bool, Bool, [DownloadRowControl])   // state, isProtected, hasRecord
        let cases: [Case] = [
            (.starting, false, true, [.pause, .cancel]),
            (downloading, false, true, [.pause, .cancel]),
            (.starting, true, true, [.cancel]),
            (downloading, true, true, [.cancel]),
            // Download Now only where it does something: a waiting row. A running protected row (`.starting`,
            // `.downloading`) is not waiting, so it never gets one. A row with no record gets none either:
            // `downloadNow(guid:)` reads the record.
            (.waitingForWiFi, false, true, [.downloadNow, .cancel]),
            (.waitingForWiFi, true, true, [.downloadNow, .cancel]),
            (.waitingForWiFi, false, false, [.cancel]),
            (.paused, false, true, [.resume, .cancel]),
            (.paused, false, false, [.cancel]),
            (.failed(.timedOut), false, true, [.retry, .remove]),
            (.failed(.needsPassword), true, true, [.retry, .remove]),
            (.failed(.other), false, false, [.remove]),
        ]
        for (index, (state, isProtected, hasRecord, expected)) in cases.enumerated() {
            XCTAssertEqual(state.controls(isProtected: isProtected, hasRecord: hasRecord), expected,
                           "case \(index): \(state), protected \(isProtected), record \(hasRecord)")
        }
    }

    func test_waitingAndPausedDownloads_countAsInProgressElsewhere() {
        // Episode rows, the sheet and the Queue show the progress glyph for them; the controls live on Downloads.
        for status in [DownloadStatus.downloading, .paused, .waitingForWiFi] {
            XCTAssertTrue(EpisodeDownloadHelper.isDownloadInProgress(task(status)), "\(status)")
        }
        XCTAssertFalse(EpisodeDownloadHelper.isDownloadInProgress(task(.failed)))
        XCTAssertFalse(EpisodeDownloadHelper.isDownloadInProgress(nil))
    }

    func test_inFlightGuids_changeOnMembershipOnly() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dm-inflight-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dm = DownloadManager(downloadsDirectory: dir, transport: FakeDownloadTransport())
        try await dm.waitUntilReady()

        dm.activeDownloads["a"] = DownloadTask(guid: "a", url: "", progress: 0, status: .downloading)
        XCTAssertEqual(dm.inFlightGuids, ["a"])
        dm.activeDownloads["a"]?.progress = 0.7
        XCTAssertEqual(dm.inFlightGuids, ["a"])
        dm.activeDownloads.removeValue(forKey: "a")
        XCTAssertEqual(dm.inFlightGuids, [])

        await dm.waitForRecordWrites()   // drain before the directory goes (the defer above removes it)
        await dm.waitForSettledOperations()
    }

    /// The reason `inFlightGuids` exists. `activeDownloads` is `@Observable`-tracked and also has a `didSet`; the
    /// first half proves a reader of `activeDownloads` is still told of a progress tick, the second that a reader
    /// of `inFlightGuids` is told only when the set of downloads changes.
    func test_inFlightGuids_readersAreNotToldOfProgressTicks() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dm-inflight-obs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dm = DownloadManager(downloadsDirectory: dir, transport: FakeDownloadTransport())
        try await dm.waitUntilReady()
        dm.activeDownloads["a"] = DownloadTask(guid: "a", url: "", progress: 0, status: .downloading)

        let progressReaderTold = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = dm.activeDownloads } onChange: { progressReaderTold.withLock { $0 += 1 } }
        let membershipReaderTold = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = dm.inFlightGuids } onChange: { membershipReaderTold.withLock { $0 += 1 } }

        dm.activeDownloads["a"]?.recordProgress(written: 10, expected: 20)
        XCTAssertEqual(progressReaderTold.withLock { $0 }, 1, "a reader of activeDownloads must hear of a tick")
        XCTAssertEqual(membershipReaderTold.withLock { $0 }, 0, "a reader of inFlightGuids must not")

        dm.activeDownloads["b"] = DownloadTask(guid: "b", url: "", progress: 0, status: .downloading)
        XCTAssertEqual(membershipReaderTold.withLock { $0 }, 1, "a new download is a membership change")

        await dm.waitForRecordWrites()
        await dm.waitForSettledOperations()
    }

    // MARK: - Pause stays in step with the transfer

    /// `canPause` reads state the manager keeps outside observation (the background task's registration, the
    /// transfer handle, a pause in progress). A row appears the moment a download is requested and the task
    /// registers a turn later, with no progress tick in between to redraw it, so Pause stayed dimmed until the
    /// first byte. Order matters here: tracking starts after the row and its record exist and before the task
    /// registers, so the only write that can notify the reader is the registration itself.
    func test_canPause_readersAreToldWhenTheBackgroundTaskRegisters() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dm-canpause-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dm = DownloadManager(downloadsDirectory: dir, transport: FakeDownloadTransport())
        try await dm.waitUntilReady()
        await dm.waitForSettledOperations()   // rehydrated: the request below is decided now, not held

        let item = QueueItem(id: "g", title: "g", podcastTitle: "P", audioUrl: "https://o.example/g.mp3",
                             artworkUrl: nil, durationSeconds: nil, podcastUrl: "", pubDate: nil)
        dm.download(DownloadRequest(queueItem: item))
        XCTAssertNotNil(dm.activeDownloads["g"], "the row exists at once")
        XCTAssertFalse(dm.canPause(guid: "g"), "its background task does not exist yet")

        let told = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = dm.canPause(guid: "g") } onChange: { told.withLock { $0 += 1 } }
        await dm.waitForSettledOperations()   // the transfer starts and registers; no progress tick arrives

        XCTAssertTrue(dm.canPause(guid: "g"))
        XCTAssertEqual(told.withLock { $0 }, 1, "a reader of canPause must hear that the task registered")
        await dm.waitForRecordWrites()
    }

    /// The counter moves for the lifecycle, never for bytes: progress ticks arrive several times a second.
    func test_transferStateRevision_movesOnRegistration_notOnProgress() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dm-revision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeDownloadTransport()
        let dm = DownloadManager(downloadsDirectory: dir, transport: fake)
        try await dm.waitUntilReady()
        await dm.waitForSettledOperations()

        let item = QueueItem(id: "g", title: "g", podcastTitle: "P", audioUrl: "https://o.example/g.mp3",
                             artworkUrl: nil, durationSeconds: nil, podcastUrl: "", pubDate: nil)
        let before = dm.transferStateRevision
        dm.download(DownloadRequest(queueItem: item))
        await dm.waitForSettledOperations()
        let registered = dm.transferStateRevision
        XCTAssertGreaterThan(registered, before, "registering the background task is a lifecycle change")

        let started = try fake.lastStart(of: "g")
        for written in [Int64(10), 20, 30] {
            dm.handleTaskProgress(taskIdentifier: started.taskIdentifier, context: started.context,
                                  written: written, expected: 100)
        }
        XCTAssertEqual(dm.activeDownloads["g"]?.bytesWritten, 30, "the ticks were delivered")
        XCTAssertEqual(dm.transferStateRevision, registered, "a progress tick is not a lifecycle change")
        await dm.waitForRecordWrites()
    }

    func test_downloadsView_neverObservesProgress() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/DownloadsView.swift")
        // Comments blanked. The file's own doc comment on `episodeRow` explains why it avoids
        // `activeDownloads`, so a raw `contains` fails on the prose, now and after the fix.
        let source = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8)))
        XCTAssertFalse(source.contains("activeDownloads"),
                       "progress ticks would re-run the whole list's filter and sort; read inFlightGuids instead")
        XCTAssertTrue(source.contains("ActiveDownloadsSection()"))
        XCTAssertTrue(source.contains("inFlightGuids"), "the empty state must account for downloads in flight")
    }

    /// The in-flight Cancel forgets the download; `deleteDownload` keeps an in-flight record, so a row
    /// wired to it would never leave. Comments blanked: the section's doc names the pitfall.
    func test_activeDownloadsSection_cancelsWithCancelDownload_neverDeleteDownload() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/Components/ActiveDownloadsSection.swift")
        let source = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8)))
        XCTAssertTrue(source.contains("cancelDownload(guid:"), "the section must cancel through cancelDownload")
        XCTAssertFalse(source.contains("deleteDownload"), "deleteDownload keeps an in-flight record")
    }

    /// At accessibility sizes the Downloading header (title beside Pause All and Resume All) and each row (artwork,
    /// text and two 44 pt buttons) squeezed their text into a sliver that wrapped between characters. Both switch to
    /// a vertical layout, and the Not Subscribed row's metadata line chooses between one line and a stack by whole
    /// items. Layout is checked on the simulator at accessibility-extra-large; this pins that the switch exists.
    func test_downloadRows_haveAnAccessibilitySizeLayout() throws {
        func masked(_ path: String) throws -> String {
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent(path)
            return String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8)))
        }
        let section = try masked("YourPods/YourPods/Views/Components/ActiveDownloadsSection.swift")
        XCTAssertEqual(SourceScanning.indices(of: "dynamicTypeSize.isAccessibilitySize", in: Array(section)).count >= 2, true,
                       "the header and the row both branch on the accessibility sizes")
        let record = try masked("YourPods/YourPods/Views/Components/DownloadedRecordRow.swift")
        XCTAssertTrue(record.contains("ViewThatFits(in: .horizontal)"), "the metadata line gives up whole items, not letters")
    }

    /// `text.line.first.and.arrowforward` is not an SF Symbol, so the Not Subscribed row's Play Next had no icon.
    /// Every other Play Next in the app uses `text.insert`.
    func test_notSubscribedRow_playNextUsesTheAppsPlayNextIcon() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/Components/DownloadedRecordRow.swift")
        let source = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8), keepStrings: true))
        XCTAssertTrue(source.contains(#"Label("Play Next", systemImage: "text.insert")"#))
        XCTAssertFalse(source.contains("text.line.first.and.arrowforward"))
    }
}

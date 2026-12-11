// YourPodsTests/DownloadRehydrationTests.swift
import XCTest
@testable import YourPods

/// What the Downloading section shows after a relaunch.
final class DownloadRehydrationTests: XCTestCase {

    private func record(_ guid: String, paused: Bool = false, failure: DownloadFailureReason? = nil) -> DownloadRecord {
        DownloadRecord(guid: guid, title: guid, podcastTitle: "P", podcastUrl: "https://n.example/feed",
                       audioUrl: "https://n.example/\(guid).mp3", artworkUrl: nil, durationSeconds: nil, pubDate: nil,
                       episodeDescription: nil, failure: failure, isPaused: paused)
    }

    private func liveTask(_ guid: String, session: DownloadSessionKind = .anyNetwork,
                          received: Int64 = 0, expected: Int64 = 0) -> DownloadTransportTask {
        DownloadTransportTask(
            taskIdentifier: DownloadTaskID.make(taskIdentifier: 1, session: session),
            context: DownloadTaskSourceContext(guid: guid, podcastURL: "https://n.example/feed",
                                               originalAudioURL: "https://n.example/\(guid).mp3"),
            session: session, bytesReceived: received, bytesExpected: expected)
    }

    func test_rehydrate_coversEveryKindOfRecord() {
        let records = [
            "live": record("live"),
            "paused": record("paused", paused: true),
            "failed": record("failed", failure: .timedOut),
            "lost": record("lost"),
            "protected": record("protected"),
            "done": record("done"),
        ]
        let tasks = DownloadRehydration.tasks(
            records: records,
            transportTasks: [liveTask("live", session: .wifiOnly, received: 50, expected: 200)],
            downloadedGuids: ["done"],
            resumeDataGuids: ["paused"],
            pendingProtectedGuids: ["protected"])

        XCTAssertEqual(tasks["live"]?.status, .downloading)
        XCTAssertEqual(tasks["live"]?.session, .wifiOnly)
        XCTAssertEqual(tasks["live"]?.bytesWritten, 50)
        XCTAssertEqual(tasks["live"]?.progress ?? 0, 0.25, accuracy: 0.001)
        XCTAssertEqual(tasks["paused"]?.status, .paused)
        XCTAssertEqual(tasks["failed"]?.status, .failed)
        XCTAssertEqual(tasks["failed"]?.failure, .timedOut)
        XCTAssertEqual(tasks["lost"]?.status, .failed)
        XCTAssertEqual(tasks["lost"]?.failure, .interrupted, "a record with no file, task or resume data was interrupted")
        XCTAssertNil(tasks["protected"], "a pending protected download is resumed by resumePendingProtectedDownloads")
        XCTAssertNil(tasks["done"], "a finished download isn't in flight")
    }

    func test_rehydrate_pausedRecordWithResumeData_isPaused() {
        let tasks = DownloadRehydration.tasks(records: ["p": record("p", paused: true)], transportTasks: [],
                                              downloadedGuids: [], resumeDataGuids: ["p"], pendingProtectedGuids: [])
        XCTAssertEqual(tasks["p"]?.status, .paused)
    }

    func test_rehydrate_resumeDataWithARecordedFailure_isFailed_soRetryCanUseTheData() {
        let tasks = DownloadRehydration.tasks(records: ["f": record("f", failure: .noConnection)], transportTasks: [],
                                              downloadedGuids: [], resumeDataGuids: ["f"], pendingProtectedGuids: [])
        XCTAssertEqual(tasks["f"]?.status, .failed)
        XCTAssertEqual(tasks["f"]?.failure, .noConnection)
    }

    func test_rehydrate_aTaskWithNoRecordStillShows() {
        let tasks = DownloadRehydration.tasks(records: [:], transportTasks: [liveTask("old")],
                                              downloadedGuids: [], resumeDataGuids: [], pendingProtectedGuids: [])
        XCTAssertEqual(tasks["old"]?.status, .downloading, "a download started by an older build still shows")
        XCTAssertEqual(tasks["old"]?.url, "https://n.example/old.mp3", "the context names the audio when no record does")
    }
}

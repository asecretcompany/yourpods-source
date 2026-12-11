// YourPodsTests/EpisodeExportSessionTests.swift
import XCTest
@testable import YourPods

/// Review Focus 5: closing the sheet gives back the loads and the temporary files.
@MainActor
final class EpisodeExportSessionTests: XCTestCase {
    private func makeFile() throws -> URL {
        try EpisodeExportDelivery.temporaryFile(markdown: "# Test\n", podcast: "Show", episode: "Episode \(UUID().uuidString)")
    }

    func test_close_cancelsTheLoads_andRemovesEveryTrackedFile() async throws {
        let session = EpisodeExportSession()
        let first = try makeFile()
        let second = try makeFile()
        XCTAssertTrue(session.track(first))
        XCTAssertTrue(session.track(second))
        var cancelled = 0

        session.close { cancelled += 1 }
        await session.settled()

        XCTAssertEqual(cancelled, 1)
        XCTAssertTrue(session.isClosed)
        XCTAssertEqual(session.removedFileCount, 2, "both tracked files were handed over for removal")
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path), "the first temporary file is gone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path), "the second temporary file is gone")
    }

    func test_EDGE_closingTwiceDoesNothingTheSecondTime() throws {
        let session = EpisodeExportSession()
        var cancelled = 0
        session.close { cancelled += 1 }
        session.close { cancelled += 1 }
        XCTAssertEqual(cancelled, 1, "a sheet that reports its disappearance twice cancels once")
    }

    func test_EDGE_aFileThatFinishesAfterTheClose_isRemovedAtOnce_andNotHandedOut() async throws {
        let session = EpisodeExportSession()
        session.close {}
        let late = try makeFile()

        XCTAssertFalse(session.track(late), "the caller must not present it")
        await session.settled()
        XCTAssertFalse(FileManager.default.fileExists(atPath: late.path), "no temporary file survives a closed sheet")
    }

    func test_Scenario_closingWithNothingBuilt_leavesNothingToRemove() async {
        let session = EpisodeExportSession()
        var cancelled = false
        session.close { cancelled = true }
        await session.settled()
        XCTAssertTrue(cancelled)
        XCTAssertTrue(session.isClosed)
        XCTAssertEqual(session.removedFileCount, 0, "nothing was built, so nothing is handed over for removal")
    }

    // MARK: - The backstop: a session released without a close

    /// Polls until `url` is gone or the deadline passes. No sleeping: it yields between looks.
    private func waitUntilGone(_ url: URL, seconds: TimeInterval = 10) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while FileManager.default.fileExists(atPath: url.path), Date() < deadline { await Task.yield() }
        return !FileManager.default.fileExists(atPath: url.path)
    }

    func test_release_withoutAClose_removesTheTrackedFiles() async throws {
        let file = try makeFile()
        autoreleasepool {
            let session: EpisodeExportSession? = EpisodeExportSession()
            XCTAssertEqual(session?.track(file), true)
        }
        let gone = await waitUntilGone(file)
        XCTAssertTrue(gone, "a sheet whose view identity vanished without onDisappear still gives its file back")
    }

    func test_EDGE_release_afterAClose_removesNothingAgain() async throws {
        let file = try makeFile()
        var session: EpisodeExportSession? = EpisodeExportSession()
        XCTAssertEqual(session?.track(file), true)
        session?.close {}
        await session?.settled()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        // Put a file back at the same place: a deinit that removed the list again would take it.
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        defer { EpisodeExportDelivery.removeTemporaryFile(file) }

        session = nil
        for _ in 0..<200 { await Task.yield() }

        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the close already gave the list back; release has nothing left to remove")
    }
}

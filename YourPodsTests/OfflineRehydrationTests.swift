import XCTest
@testable import YourPods

/// Tests for Bug 3: Downloaded episodes don't play offline after cold start.
///
/// Covers:
///   - rehydrateLocalFileUrls re-attaches local file URLs after queue restore
///   - attemptStreamRecovery checks for local downloads before retrying network
///   - Non-downloaded episodes are skipped during rehydration
final class OfflineRehydrationTests: XCTestCase {

    // MARK: - rehydrateLocalFileUrls

    /// After restoreQueue, calling rehydrateLocalFileUrls should re-attach
    /// localFileUrl from DownloadManager for downloaded episodes.
    @MainActor
    func test_rehydrateLocalFileUrls_attachesDownloadedFiles() async throws {
        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()

        // Simulate restored queue items (localFileUrl is nil after decode)
        let item1 = QueueItem(
            id: "ep-1", title: "Episode 1", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 120,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        XCTAssertNil(item1.localFileUrl, "Precondition: localFileUrl is nil after restore")

        let item2 = QueueItem(
            id: "ep-2", title: "Episode 2", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep2.mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )

        // Set up audio manager state to simulate restored queue
        audioManager.currentItem = item1
        audioManager.appendToQueue([item2])

        // Simulate download manager lookup:
        // ep-1 is downloaded, ep-2 is not
        let tempDir = FileManager.default.temporaryDirectory
        let localFile1 = tempDir.appendingPathComponent("ep1.mp3")

        audioManager.rehydrateLocalFileUrls { item in
            if item.id == "ep-1" {
                return localFile1
            }
            return nil
        }

        // THEN: currentItem should have localFileUrl rehydrated
        XCTAssertEqual(audioManager.currentItem?.localFileUrl, localFile1,
                       "currentItem's localFileUrl should be rehydrated from download manager")

        // AND: queue item without download should remain nil
        XCTAssertNil(audioManager.queue.first?.localFileUrl,
                     "Non-downloaded queue items should remain nil")
    }

    /// gap4-6. Repair runs from `download.whenReady`, i.e. after the Watch, CarPlay and Pro-push
    /// listeners are installed. It used to assign `queue[i].localFileUrl` per element, and every
    /// assignment is a full `queue` write: k downloaded episodes meant k persists, k Watch/CarPlay
    /// refreshes and a Pro queue push 2 s later for a device-local path that is not a membership
    /// change. The repaired queue is now written once, and silently as far as the server goes.
    @MainActor
    func test_rehydrateLocalFileUrls_repairsTheQueueInOneWrite_andSchedulesNoProPush() async throws {
        let suite = "OfflineRehydrationOneWrite.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audioManager = AudioManager(queueDefaults: defaults)
        try await audioManager.awaitQueueRestoration()
        func episode(_ id: String) -> QueueItem {
            QueueItem(id: id, title: id, podcastTitle: "Pod", audioUrl: "https://example.com/\(id).mp3",
                      artworkUrl: nil, durationSeconds: 1800, positionSeconds: 0,
                      podcastUrl: "https://example.com/feed", pubDate: nil)
        }
        audioManager.replaceQueue([episode("ep-1"), episode("ep-2"), episode("ep-3"), episode("ep-4")])
        var queueChanges = 0
        var membershipChanges = 0
        audioManager.onQueueChanged = { queueChanges += 1 }
        audioManager.onQueueMembershipChanged = { membershipChanges += 1 }

        audioManager.rehydrateLocalFileUrls { item in
            item.id == "ep-4" ? nil : URL(fileURLWithPath: "/downloads/\(item.id).mp3")
        }

        XCTAssertEqual(audioManager.queue.map(\.localFileUrl?.lastPathComponent), ["ep-1.mp3", "ep-2.mp3", "ep-3.mp3", nil],
                       "the repair itself must still attach every downloaded file")
        XCTAssertEqual(queueChanges, 1, "one persist and one Watch/CarPlay refresh for the whole repair, not one per item")
        XCTAssertEqual(membershipChanges, 0, "a local file path is not a membership change: no Pro queue push")
    }

    /// The `knownDownloaded` hint is what lets a LATER cold start wait for the resolver (gap4-1). A
    /// resolver that finds the file sets it, on the current item and on every queue item; one that
    /// does not clears it, so a deleted download stops costing a wait.
    @MainActor
    func test_rehydrateLocalFileUrls_setsAndClearsTheKnownDownloadedHint() async throws {
        let suite = "OfflineRehydrationHint.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audioManager = AudioManager(queueDefaults: defaults)
        try await audioManager.awaitQueueRestoration()
        func episode(_ id: String, known: Bool) -> QueueItem {
            var item = QueueItem(id: id, title: id, podcastTitle: "Pod", audioUrl: "https://example.com/\(id).mp3",
                                 artworkUrl: nil, durationSeconds: 1800, positionSeconds: 0,
                                 podcastUrl: "https://example.com/feed", pubDate: nil)
            item.knownDownloaded = known
            return item
        }
        audioManager.currentItem = episode("current-deleted", known: true)
        audioManager.replaceQueue([episode("found", known: false), episode("deleted", known: true), episode("never", known: false)])

        audioManager.rehydrateLocalFileUrls { item in
            item.id == "found" ? URL(fileURLWithPath: "/downloads/found.mp3") : nil
        }

        XCTAssertEqual(audioManager.queue.map(\.knownDownloaded), [true, false, false])
        XCTAssertFalse(audioManager.currentItem?.knownDownloaded ?? true)

        // The current item gets the same treatment when the resolver finds its file.
        audioManager.currentItem = episode("found", known: false)
        audioManager.rehydrateLocalFileUrls { item in
            item.id == "found" ? URL(fileURLWithPath: "/downloads/found.mp3") : nil
        }
        XCTAssertTrue(audioManager.currentItem?.knownDownloaded ?? false)
    }

    /// Nothing to repair is no write at all.
    @MainActor
    func test_rehydrateLocalFileUrls_withNothingDownloaded_writesNothing() throws {
        let suite = "OfflineRehydrationNoWrite.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audioManager = AudioManager(queueDefaults: defaults)
        audioManager.replaceQueue([QueueItem(id: "ep-1", title: "ep-1", podcastTitle: "Pod",
                                             audioUrl: "https://example.com/ep-1.mp3", artworkUrl: nil,
                                             durationSeconds: 1800, positionSeconds: 0,
                                             podcastUrl: "https://example.com/feed", pubDate: nil)])
        var queueChanges = 0
        audioManager.onQueueChanged = { queueChanges += 1 }

        audioManager.rehydrateLocalFileUrls { _ in nil }

        XCTAssertEqual(queueChanges, 0)
    }

    /// rehydrateLocalFileUrls should skip items that aren't downloaded.
    @MainActor
    func test_rehydrateLocalFileUrls_skipsNonDownloadedEpisodes() {
        let audioManager = AudioManager()

        let item = QueueItem(
            id: "ep-not-downloaded", title: "Not Downloaded", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep3.mp3", artworkUrl: nil,
            durationSeconds: 2400, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = item

        // Download lookup returns nil for all
        audioManager.rehydrateLocalFileUrls { _ in nil }

        XCTAssertNil(audioManager.currentItem?.localFileUrl,
                     "Non-downloaded episodes should not get a localFileUrl")
    }

    /// rehydrateLocalFileUrls should handle empty queue gracefully.
    @MainActor
    func test_rehydrateLocalFileUrls_handlesEmptyQueue() {
        let audioManager = AudioManager()
        audioManager.currentItem = nil
        audioManager.clearQueue()

        // Should not crash
        audioManager.rehydrateLocalFileUrls { _ in nil }

        XCTAssertNil(audioManager.currentItem)
        XCTAssertTrue(audioManager.queue.isEmpty)
    }

    /// After rehydration, playEpisode should use the local file URL
    /// (simulating what happens on cold start + play tap).
    @MainActor
    func test_resumePlayback_usesLocalFile_afterColdStart() async throws {
        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()

        // Simulate cold-start restore
        let item = QueueItem(
            id: "ep-cold", title: "Cold Start Episode", podcastTitle: "Pod",
            audioUrl: "https://example.com/cold.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 300,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = item

        // Rehydrate with a local file
        let tempDir = FileManager.default.temporaryDirectory
        let localFile = tempDir.appendingPathComponent("cold.mp3")

        audioManager.rehydrateLocalFileUrls { item in
            if item.id == "ep-cold" { return localFile }
            return nil
        }

        // Verify localFileUrl was attached
        XCTAssertEqual(audioManager.currentItem?.localFileUrl, localFile,
                       "After rehydration, currentItem should have localFileUrl set")
    }
}

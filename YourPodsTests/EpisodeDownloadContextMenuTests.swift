import XCTest
@testable import YourPods

/// Tests for the episode download context menu feature.
/// Validates that download actions can be triggered from queue items and episodes
/// in any context (library, queue, home).
@MainActor
final class EpisodeDownloadContextMenuTests: XCTestCase {

    private var directory: URL!
    private var managers: [DownloadManager] = []

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-context-menu-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        // Drain before the directory goes: a transfer starts in a task after readiness.
        for manager in managers {
            await manager.waitForRecordWrites()
            await manager.waitForSettledOperations()
        }
        managers.removeAll()
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    /// A manager over a temporary directory and a fake transport. A bare `DownloadManager()` starts a real transfer
    /// on the app's background session, which the system keeps after the test has ended and which a later launch
    /// lists as a nameless "Episode" in the Downloading section.
    private func makeManager() async throws -> DownloadManager {
        let manager = DownloadManager(downloadsDirectory: directory, transport: FakeDownloadTransport())
        managers.append(manager)
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()   // a request is decided once launch rehydration has finished
        return manager
    }

    // MARK: - DownloadManager: Queue Item Download Integration
    
    /// Verifies that starting a download for a QueueItem's GUID creates an active download entry.
    func test_downloadEpisode_createsActiveDownload() async throws {
        let dm = try await makeManager()
        let guid = "test-guid-\(UUID().uuidString)"
        let audioUrl = "https://example.com/episode.mp3"
        
        dm.downloadEpisode(guid: guid, audioUrl: audioUrl)
        
        let hasActive = dm.activeDownloads[guid] != nil
        XCTAssertTrue(hasActive, "Starting a download should create an active download entry")
    }
    
    /// Verifies that a second download call for the same GUID is a no-op (idempotent).
    func test_downloadEpisode_duplicateCallIsIgnored() async throws {
        let dm = try await makeManager()
        let guid = "test-dup-\(UUID().uuidString)"
        let audioUrl = "https://example.com/episode.mp3"
        
        dm.downloadEpisode(guid: guid, audioUrl: audioUrl)
        dm.downloadEpisode(guid: guid, audioUrl: audioUrl)
        
        // Should still have exactly one active download
        let activeCount = dm.activeDownloads.count
        XCTAssertEqual(activeCount, 1, "Duplicate download calls should be ignored")
    }
    
    /// Verifies that an invalid audio URL is handled gracefully (no crash, no active download).
    func test_downloadEpisode_invalidUrl_doesNotCrash() async throws {
        let dm = try await makeManager()
        let guid = "test-invalid-\(UUID().uuidString)"
        
        dm.downloadEpisode(guid: guid, audioUrl: "")
        
        let hasActive = dm.activeDownloads[guid] != nil
        XCTAssertFalse(hasActive, "Invalid URL should not create an active download")
    }
    
    // MARK: - QueueItem Download Context Menu Helpers
    //
    // `downloadLabel` / `downloadIcon` / `accessibilityActionName` used to be
    // pinned here by five near-identical one-state methods. They now take both
    // `isDownloaded` and `isFailed`, and the claim is owned — table-driven over
    // all four states × all three producers, plus the translation of each word
    // — by `EpisodeDownloadAffordanceParityTests`. Two homes for one claim is
    // how the two drift; these were strictly a subset, so they moved rather
    // than being duplicated.

    // MARK: - Failed downloads must be retryable, not an eternal spinner
    //
    // DownloadManager never removes a `.failed` entry from `activeDownloads`
    // — only success does (DownloadManager.swift:126). EpisodeDetailSheet,
    // LibraryEpisodeListView, and PodcastDetailView all used to compute
    // "busy" as `activeDownloads[guid] != nil`, which is true forever once a
    // download fails: spinner shown, control `.disabled`, and
    // `downloadEpisode`'s own retry branch (`existing.status != .failed`)
    // becomes unreachable because the button that would call it is disabled.
    //
    // `EpisodeDownloadHelper.isDownloadInProgress` / `.isDownloadFailed` are
    // the exact predicates all three call sites now use, driven through a
    // real `DownloadManager` instance (not a hand-built mirror) so a
    // regression in the real state machine shows up here too.

    /// No entry (never downloaded, or removed after success) is not "in
    /// progress" and not "failed".
    func test_isDownloadInProgress_whenNoActiveEntry_isFalse() async throws {
        let dm = try await makeManager()
        let guid = "test-nostate-\(UUID().uuidString)"

        let entry = dm.activeDownloads[guid]
        XCTAssertFalse(EpisodeDownloadHelper.isDownloadInProgress(entry))
        XCTAssertFalse(EpisodeDownloadHelper.isDownloadFailed(entry))
    }

    /// A freshly-started download is "in progress" and not "failed".
    func test_isDownloadInProgress_whenActivelyDownloading_isTrue() async throws {
        let dm = try await makeManager()
        let guid = "test-inflight-\(UUID().uuidString)"

        dm.downloadEpisode(guid: guid, audioUrl: "https://example.com/episode.mp3")

        let entry = dm.activeDownloads[guid]
        XCTAssertTrue(EpisodeDownloadHelper.isDownloadInProgress(entry),
                      "A freshly-started download should present as in-progress")
        XCTAssertFalse(EpisodeDownloadHelper.isDownloadFailed(entry))
    }

    /// The regression case: a failed entry (seeded the way the background
    /// session delegate leaves one behind, DownloadManager.swift:350) must
    /// NOT present as in-progress — otherwise the button never re-enables and
    /// the user can never retry.
    func test_isDownloadInProgress_whenFailed_isFalse() async throws {
        let dm = try await makeManager()
        let guid = "test-failed-\(UUID().uuidString)"

        dm.downloadEpisode(guid: guid, audioUrl: "https://example.com/episode.mp3")
        dm.activeDownloads[guid]?.status = .failed

        let entry = dm.activeDownloads[guid]
        XCTAssertFalse(EpisodeDownloadHelper.isDownloadInProgress(entry),
                       "A failed download must not present as in-progress: its entry is never removed, so mirroring '!= nil' as busy spins the button forever and blocks the retry path DownloadManager already supports")
        XCTAssertTrue(EpisodeDownloadHelper.isDownloadFailed(entry),
                      "A failed download must be identifiable so the UI can surface it distinctly (exclamation icon, retry)")
    }

    // MARK: - PodcastDetailView's dead retry gate
    //
    // `PodcastDetailView.swift`'s `downloadAction` checked
    // `activeDownloads[guid] == nil` directly rather than through this file.
    // That is always false for a `.failed` entry (only success removes one,
    // DownloadManager.swift:126), so once the button unlocked for a failed
    // download (the fix above), the tap still silently no-op'd: this dead
    // gate swallowed every retry, context-menu action, and VoiceOver custom
    // action routed through `downloadAction`. `shouldStartDownload` is the
    // exact decision `PodcastDetailView` now consumes at that call site, so
    // a regression here is a regression in the view's actual behavior, not a
    // disconnected mirror.

    /// No entry at all must permit starting a download.
    func test_shouldStartDownload_whenNoActiveEntry_isTrue() async throws {
        let dm = try await makeManager()
        let guid = "test-shouldstart-none-\(UUID().uuidString)"

        let entry = dm.activeDownloads[guid]
        XCTAssertTrue(EpisodeDownloadHelper.shouldStartDownload(for: entry))
    }

    /// A download genuinely in flight must NOT be re-triggered by a second tap.
    func test_shouldStartDownload_whenActivelyDownloading_isFalse() async throws {
        let dm = try await makeManager()
        let guid = "test-shouldstart-inflight-\(UUID().uuidString)"

        dm.downloadEpisode(guid: guid, audioUrl: "https://example.com/episode.mp3")

        let entry = dm.activeDownloads[guid]
        XCTAssertFalse(EpisodeDownloadHelper.shouldStartDownload(for: entry),
                       "A download already in progress must not be restarted by another tap")
    }

    /// The regression case: a failed entry must permit starting a download
    /// (a retry) — otherwise `PodcastDetailView`'s tap, context-menu, and
    /// VoiceOver custom action all dead-end silently even though the button
    /// itself is enabled and reads "Retry Download".
    func test_shouldStartDownload_whenFailed_isTrue() async throws {
        let dm = try await makeManager()
        let guid = "test-shouldstart-failed-\(UUID().uuidString)"

        dm.downloadEpisode(guid: guid, audioUrl: "https://example.com/episode.mp3")
        dm.activeDownloads[guid]?.status = .failed

        let entry = dm.activeDownloads[guid]
        XCTAssertTrue(EpisodeDownloadHelper.shouldStartDownload(for: entry),
                      "A failed download must be retryable: the view's tap gate must let a retry through, matching DownloadManager.downloadEpisode's own guard (existing.status != .failed, DownloadManager.swift:65)")
    }
}

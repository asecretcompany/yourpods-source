import XCTest
@testable import YourPods

/// A101 — `_played_dates.json` has never round-tripped.
///
/// `savePlayedDates()` writes ISO8601; `loadPlayedDates()` decoded with a stock
/// `JSONDecoder` (`.deferredToDate`, i.e. a `Double`), so the decode always threw and
/// `try?` silently discarded the file — on every launch, in every shipped build.
///
/// The user-visible consequence is narrower than it first looks, and the narrowing is
/// what makes the migration safe to design. `playedDates` has exactly one writer:
/// `PodcastManager.handleDownloadCleanup` deletes immediately under `.oncePlayed` and
/// **never records a date**; `.never` records nothing. Only `.afterOneWeek` /
/// `.afterOneMonth` call `markPlayed`. So the map only ever holds episodes played while
/// a *deferred* policy applied — and for those users time-based cleanup has simply never
/// worked, because a 7- or 30-day window can only elapse inside a single foreground
/// session.
///
/// These tests drive the real `markPlayed` / `loadPlayedDates` pair rather than a
/// re-implementation of the codec: a probe that bypasses the production path is not
/// evidence.
@MainActor
final class PlayedDatesRoundTripTests: XCTestCase {

    // MARK: - Fixture

    /// Both audio and played-date metadata live in this test’s isolated directory.
    private var playedDatesURL: URL {
        tempDir.appendingPathComponent("_played_dates.json")
    }

    private var tempDir: URL!

    /// Each test owns the complete download directory, including its metadata.
    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: playedDatesURL)
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try await super.tearDown()
    }

    /// A stand-in for a downloaded file — `markPlayed` guards on `downloadedFiles`.
    private func makeDownloadedFile(_ name: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try Data("fake audio".utf8).write(to: url)
        return url
    }

    /// Writes the file exactly as the shipped `savePlayedDates()` does: a flat
    /// `[String: Date]` encoded with `.iso8601`, no version marker.
    private func writeLegacyFile(_ dates: [String: Date]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(
            at: playedDatesURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try encoder.encode(dates).write(to: playedDatesURL, options: .atomic)
    }

    // MARK: - The round trip

    /// Scenario: mark an episode played, then reload. The date must survive.
    func test_playedDate_survivesAReload() async throws {
        let dm = DownloadManager(downloadsDirectory: tempDir)
        try await dm.waitUntilReady()
        let guid = "a101-round-trip"
        dm.downloadedFiles[guid] = try makeDownloadedFile("rt.mp3")

        dm.markPlayed(guid: guid, policy: .afterOneWeek)
        let written = try XCTUnwrap(dm.playedDates[guid], "markPlayed must record a date")

        // Drop the in-memory copy and re-read from disk through the production loader.
        dm.playedDates = [:]
        dm.loadPlayedDates()

        let reloaded = try XCTUnwrap(
            dm.playedDates[guid],
            "The played date must survive a reload — this is the A101 defect"
        )
        XCTAssertEqual(reloaded.timeIntervalSince1970, written.timeIntervalSince1970, accuracy: 1.0)
    }

    // MARK: - The migration

    /// A legacy file becomes readable for the first time when the decode is fixed. Every
    /// date in it is, by construction, older than the window that was meant to expire it
    /// — so a naive fix expires the user's entire download library in one foreground.
    /// The grace stamp restarts the clock instead: nothing is already past its window.
    func test_legacyFile_isGraceStamped_soNothingExpiresImmediately() async throws {
        let guid = "a101-legacy"
        let playedLongAgo = Date().addingTimeInterval(-365 * 24 * 3600)
        try writeLegacyFile([guid: playedLongAgo])

        let dm = DownloadManager(downloadsDirectory: tempDir)
        try await dm.waitUntilReady()
        dm.downloadedFiles[guid] = try makeDownloadedFile("legacy.mp3")

        let loaded = try XCTUnwrap(
            dm.playedDates[guid],
            "A legacy ISO8601 file must now load — this is the A101 defect"
        )
        XCTAssertEqual(
            loaded.timeIntervalSinceNow, 0, accuracy: 60,
            "A legacy date must be stamped to ~now, not left a year in the past"
        )

        // And the sweep that runs on the very next foreground must not expire it.
        dm.cleanupExpiredDownloads(globalPolicy: .afterOneMonth, podcastPolicies: [:])
        await dm.waitForSettledOperations()
        XCTAssertNotNil(
            dm.downloadedFiles[guid],
            "The first foreground after the fix must not bulk-delete a year of downloads"
        )
    }

    /// The grace stamp is one-shot: it applies to the legacy shape only. Once the file
    /// has been rewritten in the versioned shape, a reload must preserve real dates —
    /// otherwise nothing would ever expire again.
    func test_graceStamp_appliesOnlyOnce_soLaterReloadsKeepRealDates() async throws {
        let guid = "a101-once"
        try writeLegacyFile([guid: Date().addingTimeInterval(-365 * 24 * 3600)])

        let dm = DownloadManager(downloadsDirectory: tempDir)
        try await dm.waitUntilReady()
        dm.downloadedFiles[guid] = try makeDownloadedFile("once.mp3")
        _ = try XCTUnwrap(dm.playedDates[guid])

        // Age the stamped entry past a one-week window and persist it in the new shape.
        let aged = Date().addingTimeInterval(-8 * 24 * 3600)
        dm.playedDates[guid] = aged
        dm.savePlayedDates()

        dm.playedDates = [:]
        dm.loadPlayedDates()

        let reloaded = try XCTUnwrap(dm.playedDates[guid])
        XCTAssertEqual(
            reloaded.timeIntervalSince1970, aged.timeIntervalSince1970, accuracy: 1.0,
            "A second load must not re-stamp — only the legacy shape is migrated"
        )
    }

    // MARK: - The policy recorded at play time

    /// The hazard the recorded policy closes. An entry can only be written under a
    /// deferred policy, but the sweeper re-resolves the policy at *sweep* time, and an
    /// override that no longer resolves — podcast unsubscribed, episode row pruned —
    /// silently falls through to the global default. When that default is `.oncePlayed`
    /// (the shipped default), `shouldDelete` is unconditional and a "keep for a month"
    /// download dies. The deletion site cannot tell that apart from a deliberate policy
    /// change, so the policy travels with the record instead.
    func test_recordedPolicy_isHonoured_whenTheOverrideNoLongerResolves() async throws {
        let dm = DownloadManager(downloadsDirectory: tempDir)
        try await dm.waitUntilReady()
        let guid = "a101-recorded"
        dm.downloadedFiles[guid] = try makeDownloadedFile("recorded.mp3")

        // Played 3 days ago under "keep for a month".
        dm.markPlayed(guid: guid, policy: .afterOneMonth)
        dm.playedDates[guid] = Date().addingTimeInterval(-3 * 24 * 3600)

        // The override fails to resolve, so the sweeper sees only the global default.
        dm.cleanupExpiredDownloads(globalPolicy: .oncePlayed, podcastPolicies: [:])
        await dm.waitForSettledOperations()

        XCTAssertNotNil(
            dm.downloadedFiles[guid],
            "A download kept under .afterOneMonth must not be deleted because its override stopped resolving"
        )
    }

    /// The recorded policy still expires on its own terms — it defers deletion, it does
    /// not prevent it.
    func test_recordedPolicy_stillExpires_pastItsOwnWindow() async throws {
        let dm = DownloadManager(downloadsDirectory: tempDir)
        try await dm.waitUntilReady()
        let guid = "a101-expires"
        dm.downloadedFiles[guid] = try makeDownloadedFile("expires.mp3")

        dm.markPlayed(guid: guid, policy: .afterOneWeek)
        dm.playedDates[guid] = Date().addingTimeInterval(-8 * 24 * 3600)

        dm.cleanupExpiredDownloads(globalPolicy: .oncePlayed, podcastPolicies: [:])
        await dm.waitForSettledOperations()

        XCTAssertNil(
            dm.downloadedFiles[guid],
            "An entry past its recorded window must still be swept"
        )
    }

    /// EDGE: a legacy entry carries no recorded policy, so it must keep behaving exactly
    /// as it does today — the resolved policy wins. This pins the behaviour that
    /// `DownloadCleanupTests.test_cleanupExpiredDownloads_perPodcastOverridesGlobal`
    /// asserts, so the migration cannot quietly change it.
    func test_EDGE_legacyEntryWithNoRecordedPolicy_stillObeysTheResolvedPolicy() async throws {
        let dm = DownloadManager(downloadsDirectory: tempDir)
        try await dm.waitUntilReady()
        let guid = "a101-legacy-policy"
        dm.downloadedFiles[guid] = try makeDownloadedFile("legacypolicy.mp3")

        // Set directly, as the pre-existing tests do — no policy recorded.
        dm.playedDates[guid] = Date()

        dm.cleanupExpiredDownloads(globalPolicy: .never, podcastPolicies: [guid: .oncePlayed])
        await dm.waitForSettledOperations()

        XCTAssertNil(
            dm.downloadedFiles[guid],
            "With no recorded policy the resolved override must still win"
        )
    }
}

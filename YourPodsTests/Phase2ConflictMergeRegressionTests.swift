import XCTest
@testable import YourPods

/// Regression tests for the server-conflict merge (ProSyncOrchestrator Step 5f).
///
/// **URL-rewrite delivery (HIGH):** server URL rewrites were appended to `pendingUrlRewrites` with
/// NO `syncConflictStrategy` gate and NO dedup — violating the "respect syncConflictStrategy
/// in all code paths" hard rule, producing duplicate `Identifiable` ids (oldUrl) that break
/// the SwiftUI conflict list, and a sheet that re-pops forever after the user taps "Keep local".
///
/// **Server position conflict dedup (MED):** server position conflicts were de-duped against locally-detected
/// conflicts by testing the server's audio URL against a `Set` of local *GUIDs* (URL != GUID),
/// so the guard never fired and the same episode produced two rows in the Sync Conflicts sheet.
@MainActor
final class Phase2ConflictMergeRegressionTests: XCTestCase {

    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    override func setUp() async throws {
        try await super.setUp()
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
    }

    override func tearDown() async throws {
        playerManager = nil
        audioManager = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func rewrite(_ old: String, _ new: String) -> URLRewriteConflict {
        URLRewriteConflict(oldUrl: old, newUrl: new, podcastTitle: nil, artworkUrl: nil)
    }

    private func localConflict(guid: String, audioUrl: String) -> SyncConflict {
        SyncConflict(
            episodeGuid: guid, episodeTitle: "T", podcastTitle: "P",
            podcastUrl: "https://example.com/pod", artworkUrl: nil, audioUrl: audioUrl,
            localPosition: 100, serverPosition: 500, serverTimestamp: 1000,
            totalDuration: 3600, occurrenceCount: 1
        )
    }

    /// The server keys conflicts by episodeUrl and sends no numeric id, so rows are
    /// distinguished here by their URL — there is no `id:` to pass.
    private func serverConflict(episodeUrl: String) -> ProServerConflict {
        ProServerConflict(
            episodeUrl: episodeUrl, episodeGuid: nil, podcastUrl: "https://example.com/pod",
            localPosition: 100, serverPosition: 500, duration: 3600,
            deviceId: "yourpods-iPhone-test", serverCompleted: nil, occurrenceCount: 1,
            updatedAt: nil, episodeTitle: nil, podcastTitle: nil, artUrl: nil
        )
    }

    // MARK: - deliverUrlRewrites respects strategy + dedups

    func test_deliverUrlRewrites_noOp_whenStrategyServerWins() {
        playerManager.deliverUrlRewrites([rewrite("a", "b")], strategy: .serverWins)
        XCTAssertTrue(playerManager.pendingUrlRewrites.isEmpty,
            "URL rewrites must not surface when strategy is .serverWins (user opted out of prompts)")
    }

    func test_deliverUrlRewrites_noOp_whenStrategyDeviceWins() {
        playerManager.deliverUrlRewrites([rewrite("a", "b")], strategy: .deviceWins)
        XCTAssertTrue(playerManager.pendingUrlRewrites.isEmpty,
            "URL rewrites must not surface when strategy is .deviceWins")
    }

    func test_deliverUrlRewrites_appends_whenStrategyAsk() {
        playerManager.deliverUrlRewrites([rewrite("a", "b")], strategy: .ask)
        XCTAssertEqual(playerManager.pendingUrlRewrites.map(\.oldUrl), ["a"])
    }

    func test_deliverUrlRewrites_dedupesByOldUrl_acrossCalls() {
        playerManager.deliverUrlRewrites([rewrite("a", "b")], strategy: .ask)
        // Next sync returns the same unresolved rewrite again:
        playerManager.deliverUrlRewrites([rewrite("a", "b")], strategy: .ask)
        XCTAssertEqual(playerManager.pendingUrlRewrites.count, 1,
            "Same oldUrl must not be appended twice — duplicate Identifiable id breaks the SwiftUI list")
    }

    func test_deliverUrlRewrites_skipsRejected() {
        playerManager.recordRejectedUrlRewrite(oldUrl: "a")
        playerManager.deliverUrlRewrites([rewrite("a", "b")], strategy: .ask)
        XCTAssertTrue(playerManager.pendingUrlRewrites.isEmpty,
            "A rewrite the user rejected must not re-surface on the next sync (no re-pop-forever)")
    }

    func test_recordRejectedUrlRewrite_removesFromPending() {
        playerManager.deliverUrlRewrites([rewrite("a", "b")], strategy: .ask)
        playerManager.recordRejectedUrlRewrite(oldUrl: "a")
        XCTAssertTrue(playerManager.pendingUrlRewrites.isEmpty,
            "Rejecting a rewrite must remove it from the pending list immediately")
    }

    // MARK: - Server position conflicts dedup against local by audio URL

    func test_mergeServerConflicts_dedupesAgainstLocal_byAudioUrl() {
        let url = "https://example.com/ep1.mp3"
        let local = [localConflict(guid: "real-guid-1", audioUrl: url)]
        let server = [serverConflict(episodeUrl: url)]  // server keys by audio URL
        let merged = ProSyncOrchestrator.mergedServerPositionConflicts(local: local, server: server)
        XCTAssertTrue(merged.isEmpty,
            "Server conflict for the same episode (audioUrl) as a local conflict must be deduped — not shown twice")
    }

    func test_mergeServerConflicts_keepsServerOnlyConflict() {
        let server = [serverConflict(episodeUrl: "https://example.com/only.mp3")]
        let merged = ProSyncOrchestrator.mergedServerPositionConflicts(local: [], server: server)
        XCTAssertEqual(merged.count, 1, "A server-only conflict must still be surfaced")
        XCTAssertEqual(merged.first?.isServerOriginated, true,
            "Surfaced server conflict must be flagged server-originated, or the resolution push never fires and the server row re-prompts forever")
        XCTAssertEqual(merged.first?.localPosition, 100,
            "The server's localPosition must survive the merge; it is what the sheet offers as this device's position")
        XCTAssertEqual(merged.first?.serverPosition, 500)
    }

    func test_mergeServerConflicts_dedupesByGuidFallback() {
        // Edge: server conflict's episodeUrl matches a local conflict's GUID (fallback key).
        let local = [localConflict(guid: "shared-key", audioUrl: "https://example.com/x.mp3")]
        let server = [serverConflict(episodeUrl: "shared-key")]
        let merged = ProSyncOrchestrator.mergedServerPositionConflicts(local: local, server: server)
        XCTAssertTrue(merged.isEmpty, "GUID-keyed dedup must still work as a fallback")
    }

    // MARK: - Unusable wire seconds (audit: trapping Int(_:) of wire doubles)

    private func serverConflict(_ url: String, local: Double?, server: Double?, duration: Double?) -> ProServerConflict {
        ProServerConflict(
            episodeUrl: url, episodeGuid: nil, podcastUrl: nil,
            localPosition: local, serverPosition: server, duration: duration,
            deviceId: nil, serverCompleted: nil, occurrenceCount: 1,
            updatedAt: nil, episodeTitle: nil, podcastTitle: nil, artUrl: nil
        )
    }

    /// `GET /sync-conflicts` seconds are unchecked float64. A position that is not a usable number of seconds raises no
    /// row (and does not trap); an unusable duration is no duration; an absent position is still 0.
    func test_mergeServerConflicts_unusableSeconds_raiseNoRow_andNeverTrap() {
        let rows: [(name: String, local: Double?, server: Double?, duration: Double?, kept: Bool, expectedDuration: Int?)] = [
            ("usable", 100.9, 500.2, 3600.7, true, 3600),
            ("server 1e300", 100, 1e300, 3600, false, nil),
            ("local 1e300", 1e300, 500, 3600, false, nil),
            ("server infinity", 100, .infinity, 3600, false, nil),
            ("local -infinity", -.infinity, 500, 3600, false, nil),
            ("server nan", 100, .nan, 3600, false, nil),
            ("duration 1e300", 100, 500, 1e300, true, nil),
            ("duration infinity", 100, 500, .infinity, true, nil),
            ("absent positions", nil, nil, nil, true, nil),
        ]
        for row in rows {
            let merged = ProSyncOrchestrator.mergedServerPositionConflicts(
                local: [], server: [serverConflict("https://example.com/\(row.name).mp3",
                                                   local: row.local, server: row.server, duration: row.duration)])
            XCTAssertEqual(merged.count, row.kept ? 1 : 0, row.name)
            guard row.kept, let conflict = merged.first else { continue }
            XCTAssertEqual(conflict.totalDuration, row.expectedDuration, row.name)
            XCTAssertEqual(conflict.localPosition, row.local.map { Int($0) } ?? 0, row.name)
            XCTAssertEqual(conflict.serverPosition, row.server.map { Int($0) } ?? 0, row.name)
        }
    }

    /// An unusable row is skipped before its URL is claimed, so a usable row for the same episode still surfaces.
    func test_mergeServerConflicts_unusableRow_doesNotShadowAUsableRowForTheSameUrl() {
        let url = "https://example.com/ep.mp3"
        let merged = ProSyncOrchestrator.mergedServerPositionConflicts(
            local: [], server: [serverConflict(url, local: 100, server: 1e300, duration: nil),
                                serverConflict(url, local: 100, server: 500, duration: nil)])
        XCTAssertEqual(merged.map(\.serverPosition), [500])
    }

    /// The server's `url_rewrite` pseudo-rows carry duration -1. It is in range, so the row and its -1 pass through unchanged.
    func test_mergeServerConflicts_keepsAUrlRewritePseudoRow_withItsMinusOneDuration() {
        let rows = [serverConflict("https://old.example/ep.mp3", local: 0, server: 0, duration: -1),
                    serverConflict("https://older.example/ep.mp3", local: nil, server: nil, duration: -1)]
        let merged = ProSyncOrchestrator.mergedServerPositionConflicts(local: [], server: rows)
        XCTAssertEqual(merged.map(\.audioUrl), rows.map(\.episodeUrl))
        XCTAssertEqual(merged.map(\.totalDuration), [-1, -1])
        XCTAssertEqual(merged.map(\.localPosition), [0, 0])
        XCTAssertEqual(merged.map(\.serverPosition), [0, 0])
    }
}

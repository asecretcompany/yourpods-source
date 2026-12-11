import SwiftData
import XCTest
@testable import YourPods

/// Audit SYNC-14 (second bullet): Force Pull wiped the action map before it knew it could reach the server.
/// `clearActionMapAndConflicts()` persists at once, so an offline Force Pull erased this device's listening
/// positions durably, and the server pull that was meant to replace them had thrown.
///
/// The map is now cleared only after the subscription pull returns, and still before the episode-action pull
/// (`CorruptionRecoveryTests` pins that half: a stale position must not conflict with the server's).
@MainActor
final class ForcePullActionMapTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let testProfileId = "test-profile-force-pull-action-map"

    /// `UserDefaults` key the service persists its conflict counters under.
    private let conflictCountsKey = "syncConflictCounts"

    override func setUp() async throws {
        try await super.setUp()
        clearTestState()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        // Seeded before the manager exists, so the service loads it at init like a real launch.
        UserDefaults.standard.set(try JSONEncoder().encode(["ep-1": 2]), forKey: conflictCountsKey)
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        clearTestState()
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    /// Per-profile defaults keys under the fixed id, plus the scoped action-map and outbox files.
    private func clearTestState() {
        let keys = [
            "activeProfileId",
            "subscriptionUrls_\(testProfileId)",
            "lastSubscriptionSync_\(testProfileId)",
            "lastEpisodeActionSync_\(testProfileId)",
            "pendingSubscriptionAdds_\(testProfileId)",
            "pendingSubscriptionRemovals_\(testProfileId)",
            "pendingSubscriptionFetches_\(testProfileId)",
            "episodeActionMap",
            conflictCountsKey,
            "serverProfiles",
            "podcastSettingsCursor_\(testProfileId)_force-pull-wire",
            "podcastSettingsCursor_\(testProfileId)_force-pull-fork",
            "podcastSettingsCursor_\(testProfileId)-other_force-pull-wire",
        ]
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
        let files = [
            EpisodeActionSyncService.actionMapFileURL(forProfile: testProfileId),
            EpisodeActionSyncService.completionOutboxFileURL(forProfile: testProfileId),
        ]
        for file in files {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: file.appendingPathExtension("bak"))
        }
    }

    // MARK: - Helpers

    private func playAction(guid: String, position: Int) -> EpisodeAction {
        EpisodeAction(
            podcast: "https://example.com/podcast",
            episode: "https://example.com/\(guid).mp3",
            guid: guid,
            action: "play",
            timestamp: 1_700_000_000,
            position: position,
            started: 0,
            total: 1800,
            device: "this-device"
        )
    }

    /// Seeds the map and writes it to its scoped file at once (the throttled path may not write for a minute).
    private func seedActionMap() {
        manager.episodeActionSync.replaceActionMap([
            "ep-1": playAction(guid: "ep-1", position: 500),
            "ep-2": playAction(guid: "ep-2", position: 700),
        ])
    }

    /// The scoped file the service persists to, and a guard that it is this test's profile's.
    private func actionMapFile() -> URL {
        let url = EpisodeActionSyncService.actionMapFileURL(forProfile: manager.episodeActionSync.effectiveProfileId)
        XCTAssertTrue(url.lastPathComponent.contains(testProfileId),
                      "the persisted-file assertions must read this test's profile file, not \(url.lastPathComponent)")
        return url
    }

    /// guid → "position" for the persisted file; nil when the file is absent or unreadable.
    private func persistedPositions() -> [String: Int]? {
        guard let data = try? Data(contentsOf: actionMapFile()),
              let map = try? JSONDecoder().decode([String: EpisodeAction].self, from: data) else { return nil }
        return map.mapValues { $0.position ?? -1 }
    }

    private func inMemoryPositions() -> [String: Int] {
        manager.actionMap.mapValues { $0.position ?? -1 }
    }

    private func persistedConflictCounts() -> [String: Int]? {
        UserDefaults.standard.data(forKey: conflictCountsKey)
            .flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) }
    }

    // MARK: - Tests

    func test_forcePull_preservesActionMap_whenSubscriptionPullThrows() async throws {
        seedActionMap()
        let client = ForcePullActionMapClient(pullFailure: URLError(.notConnectedToInternet))
        manager.setSyncClient(client, deviceId: "test-device")

        let expected = ["ep-1": 500, "ep-2": 700]
        // The assertions below are only evidence if this is true first: map and file both hold the seed.
        XCTAssertEqual(inMemoryPositions(), expected, "Precondition: the map is seeded in memory")
        XCTAssertEqual(persistedPositions(), expected, "Precondition: the map is seeded on disk")
        XCTAssertEqual(persistedConflictCounts(), ["ep-1": 2], "Precondition: conflict counters are seeded")

        do {
            _ = try await manager.forcePullFromServer(strategy: .serverWins)
            XCTFail("Force Pull must throw when the subscription pull cannot reach the server")
        } catch {
            XCTAssertTrue(error is URLError, "the client's error reaches the caller unchanged, got \(error)")
        }

        XCTAssertEqual(inMemoryPositions(), expected,
                       "an offline Force Pull must not erase this device's listening positions")
        XCTAssertEqual(persistedPositions(), expected,
                       "…and the persisted action map file is unchanged, since clearing it persists at once")
        XCTAssertEqual(persistedConflictCounts(), ["ep-1": 2],
                       "the conflict counters are kept with the map")
        let pulledActions = await client.episodeActionPulls
        XCTAssertEqual(pulledActions, 0, "a failed subscription pull stops the Force Pull before the action pull")
    }

    func test_forcePull_clearsTheActionMap_afterASuccessfulSubscriptionPull() async throws {
        seedActionMap()
        let client = ForcePullActionMapClient(pullFailure: nil)
        manager.setSyncClient(client, deviceId: "test-device")
        XCTAssertEqual(persistedPositions(), ["ep-1": 500, "ep-2": 700], "Precondition: the map is seeded on disk")

        _ = try await manager.forcePullFromServer(strategy: .serverWins)

        XCTAssertTrue(manager.actionMap.isEmpty,
                      "a Force Pull that reached the server starts the action map from the server's state")
        XCTAssertEqual(persistedPositions(), [:], "…durably: the persisted file is the empty map")
        XCTAssertEqual(persistedConflictCounts(), [:], "…and the conflict counters are cleared with it")
        let pulledActions = await client.episodeActionPulls
        XCTAssertEqual(pulledActions, 1, "the episode-action pull still runs after the clear")
    }

    /// Audit 04.6: the subscription step's cancellation gates return `[]` instead of throwing, so a Force Pull cancelled
    /// by backgrounding saw a normal return, cleared the action map durably and went on to pull episode actions.
    func test_forcePull_keepsTheActionMap_whenTheSubscriptionStepIsCancelledMidFetch() async throws {
        let newShow = "https://example.com/force-pull-new-show.xml"
        let feeds = ScriptedFeedFetcher()
        manager = PodcastManager(modelContext: context, feedFetcher: feeds)
        seedActionMap()
        let spy = GPodderOrchestratorSpy()
        await spy.setSubscriptionDelta(add: [newShow], remove: [])
        manager.setSyncClient(spy, deviceId: "test-device")
        let pm: PodcastManager = manager
        feeds.setProbe { pm.cancelActiveSync(); return false }   // backgrounding lands while the new show is fetched
        let expected = ["ep-1": 500, "ep-2": 700]
        XCTAssertEqual(persistedPositions(), expected, "Precondition: the map is seeded on disk")

        _ = try? await manager.forcePullFromServer(strategy: .serverWins)

        XCTAssertEqual(feeds.fetchCount(of: newShow), 1, "precondition: the cancel landed inside the subscription step")
        XCTAssertEqual(inMemoryPositions(), expected, "a cancelled subscription step must not let Force Pull clear the map")
        XCTAssertEqual(persistedPositions(), expected, "…nor the persisted file, which the clear writes at once")
        let pulled = await spy.getEpisodeActionsCalled
        XCTAssertFalse(pulled, "and Force Pull stops before its episode-action pull")
    }

    /// Force Pull is the recovery tool for a library that has drifted from the server: the next per-podcast settings pull must
    /// be a full one, not a delta from a cursor that may be what drifted. Removed (never zeroed), for every wire profile of
    /// this local profile, and whether or not the server could be reached; another local profile's cursor stays.
    func test_forcePull_startsThePerPodcastSettingsCursorOver() async throws {
        let wires = ["force-pull-wire", "force-pull-fork"]
        let otherProfileKey = "podcastSettingsCursor_\(testProfileId)-other_force-pull-wire"
        for failure in [nil, URLError(.notConnectedToInternet)] as [URLError?] {
            for wire in wires {
                manager.recordPodcastSettingsCursor("2026-10-22T10:00:00.123456Z", afterFullPull: true,
                                                    localProfileId: testProfileId, profileName: wire)
                XCTAssertNotNil(manager.podcastSettingsSince(localProfileId: testProfileId, profileName: wire),
                                "precondition: \(wire) has a cursor")
            }
            manager.recordPodcastSettingsCursor("2026-10-22T10:00:00.123456Z", afterFullPull: true,
                                                localProfileId: "\(testProfileId)-other", profileName: "force-pull-wire")
            manager.setSyncClient(ForcePullActionMapClient(pullFailure: failure), deviceId: "test-device")

            _ = try? await manager.forcePullFromServer(strategy: .serverWins)

            for wire in wires {
                XCTAssertNil(UserDefaults.standard.object(forKey: "podcastSettingsCursor_\(testProfileId)_\(wire)"),
                             "[\(failure == nil ? "reachable" : "offline")] \(wire): the cursor is removed")
                XCTAssertNil(manager.podcastSettingsSince(localProfileId: testProfileId, profileName: wire),
                             "[\(failure == nil ? "reachable" : "offline")] \(wire): so the next pull sends no since")
            }
            XCTAssertNotNil(UserDefaults.standard.object(forKey: otherProfileKey),
                            "another local profile's cursor is not touched")
        }
    }
}

// MARK: - Mock

/// A gPodder-shaped client whose subscription pull can fail the way an offline one does.
private actor ForcePullActionMapClient: SyncClient {
    private let pullFailure: (any Error)?
    private(set) var episodeActionPulls = 0

    init(pullFailure: (any Error)?) { self.pullFailure = pullFailure }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        if let pullFailure { throw pullFailure }
        return SubscriptionDelta(add: [], remove: [], timestamp: 2000)
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }

    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] {
        episodeActionPulls += 1
        return []
    }

    var supportsQueueSync: Bool { false }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    var supportsSettingsSync: Bool { false }
}

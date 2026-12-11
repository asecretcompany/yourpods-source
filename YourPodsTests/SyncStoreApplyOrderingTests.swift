import XCTest
import SwiftData
@testable import YourPods

/// Two `SyncStore` applies can interleave: the actor is re-entrant at every `await`, and a
/// launch pull, an episode-change pull and a full sync each start one. Each apply carries
/// the action map as it stood when it started. The newer snapshot must win: an older
/// apply that resumes after a newer one has started must stop, not write its older map
/// over episodes the newer one already settled.
///
/// NOT `@MainActor` — exercises the actor in its natural isolation.
final class SyncStoreApplyOrderingTests: XCTestCase {

    private var container: ModelContainer!
    private let feedUrl = "https://example.com/ordering-feed"
    private let guid = "ordering-ep-1"

    override func setUp() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        self.container = container
        // Locals, so the main-actor closure does not capture `self` (a non-Sendable test case).
        let feedUrl = self.feedUrl
        let guid = self.guid
        await MainActor.run {
            let podcast = Podcast(url: feedUrl, title: "Ordering")
            container.mainContext.insert(podcast)
            let ep = Episode(guid: guid, title: "Episode 1",
                             audioUrl: "https://example.com/ordering/ep1.mp3",
                             pubDate: Date(), durationSeconds: 3600, podcast: podcast)
            container.mainContext.insert(ep)
            try! container.mainContext.save()
        }
    }

    override func tearDown() async throws {
        container = nil
    }

    // MARK: - Helpers

    private func action(_ kind: String, position: Int? = nil, at timestamp: Int) -> EpisodeAction {
        EpisodeAction(podcast: feedUrl, episode: "https://example.com/ordering/ep1.mp3",
                      guid: guid, action: kind, timestamp: timestamp,
                      position: position, started: position == nil ? nil : 0,
                      total: position == nil ? nil : 3600, device: "other-device")
    }

    private var finish: EpisodeAction { action("play", position: 3600, at: 200) }
    private var markedNew: EpisodeAction { action("new", at: 200) }

    private func episode() async -> (isPlayed: Bool, listenedSeconds: Int) {
        // Locals, so the main-actor closure does not capture `self` (a non-Sendable test case).
        let container = self.container!
        let id = guid
        return await MainActor.run {
            container.mainContext.refreshAllFromStore()
            let ep = try! container.mainContext.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == id })).first!
            return (ep.isPlayed, ep.listenedSeconds)
        }
    }

    /// Runs one apply that parks the first time it asks for the playing episode, until
    /// `release()`. Generations stand in for the order the snapshots were read on main.
    private func startParkedApply(_ store: SyncStore, map: [String: EpisodeAction], generation: Int,
                                  gate: ApplyGate) -> Task<EpisodeActionApplyOutcome, Never> {
        Task {
            await store.applyEpisodeActions(
                actionMap: map, strategy: .serverWins, deviceId: "this-device",
                generation: generation,
                currentlyPlayingGuidProvider: { await gate.park() }
            )
        }
    }

    private func waitUntilParked(_ gate: ApplyGate) async {
        for _ in 0..<5_000 where await !gate.isParked { await Task.yield() }
        let parked = await gate.isParked
        XCTAssertTrue(parked, "precondition: the apply must be parked mid-walk")
    }

    // MARK: - The newer snapshot wins

    func test_olderSnapshotNeverWritesAfterANewerOne() async {
        let rows: [(name: String, older: EpisodeAction, newer: EpisodeAction, expectPlayed: Bool)] = [
            ("an older un-play resuming after a newer finish", markedNew, finish, true),
            ("an older finish resuming after a newer un-play", finish, markedNew, false),
        ]
        for row in rows {
            try! await setUp()
            let store = SyncStore(container: container)
            let gate = await ApplyGate()
            let older = startParkedApply(store, map: [guid: row.older], generation: 1, gate: gate)
            await waitUntilParked(gate)

            let newerOutcome = await store.applyEpisodeActions(
                actionMap: [guid: row.newer], strategy: .serverWins, deviceId: "this-device", generation: 2
            )
            XCTAssertEqual(newerOutcome.updatedCount, row.expectPlayed ? 1 : 0, "[\(row.name)] precondition: the newer apply ran")

            await gate.release()
            let olderOutcome = await older.value

            let ep = await episode()
            XCTAssertEqual(ep.isPlayed, row.expectPlayed, "[\(row.name)] the older snapshot wrote last")
            XCTAssertTrue(olderOutcome.skippedActionsForPlayingEpisodes.isEmpty,
                          "[\(row.name)] a superseded apply hands nothing back to apply on main")
        }
    }

    /// A newer apply that is itself cancelled must not hand the walk back to the older
    /// one: resuming would write the older map, which is the bug. The episode is left
    /// for the next apply, which lands it.
    func test_EDGE_supersededApply_staysStopped_whenItsSupersederIsCancelled_andTheNextApplyHeals() async {
        let store = SyncStore(container: container)
        let olderGate = await ApplyGate()
        let newerGate = await ApplyGate()
        let older = startParkedApply(store, map: [guid: action("play", position: 500, at: 100)],
                                     generation: 1, gate: olderGate)
        await waitUntilParked(olderGate)

        let newer = startParkedApply(store, map: [guid: finish], generation: 2, gate: newerGate)
        await waitUntilParked(newerGate)
        newer.cancel()
        await newerGate.release()
        _ = await newer.value

        await olderGate.release()
        _ = await older.value

        let stranded = await episode()
        XCTAssertEqual(stranded.listenedSeconds, 0, "the superseded apply resumed and wrote its older position")
        XCTAssertFalse(stranded.isPlayed)

        _ = await store.applyEpisodeActions(actionMap: [guid: finish], strategy: .serverWins,
                                            deviceId: "this-device", generation: 3)
        let healed = await episode()
        XCTAssertTrue(healed.isPlayed, "the next apply lands what the cancelled one did not")
    }

    /// Control: applies that never overlap both land, in order.
    func test_sequentialApplies_bothLand() async {
        let store = SyncStore(container: container)
        _ = await store.applyEpisodeActions(actionMap: [guid: action("play", position: 500, at: 100)],
                                            strategy: .serverWins, deviceId: "this-device", generation: 1)
        let first = await episode()
        XCTAssertEqual(first.listenedSeconds, 500)
        _ = await store.applyEpisodeActions(actionMap: [guid: finish], strategy: .serverWins,
                                            deviceId: "this-device", generation: 2)
        let second = await episode()
        XCTAssertTrue(second.isPlayed)
    }
}

/// Parks an apply inside its per-podcast hop to the main actor until released.
@MainActor
private final class ApplyGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    var isParked: Bool { continuation != nil }

    func park() async -> String? {
        guard !released else { return nil }
        await withCheckedContinuation { continuation = $0 }
        return nil
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

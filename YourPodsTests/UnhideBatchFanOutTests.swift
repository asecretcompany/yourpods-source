import XCTest
import SwiftData
@testable import YourPods

/// `PodcastManager` must unhide a selection in one request, not one per episode.
///
/// `hideEpisodes` has always built a batch and sent one
/// `POST /episodes/hide`; `unhideEpisodes` looped `client.unhideEpisode` instead,
/// sequentially, awaiting each round trip. So "Unhide All Episodes (665)" — the
/// button whose entire purpose is that restoring hundreds of hidden episodes by
/// hand is unreasonable — made 665 sequential requests, in exactly its design
/// case. The server grew the array form on 2026-08-23 and iOS never adopted it.
///
/// The fan-out is the bug, so the assertion is a *count*: one call carrying every
/// URL, and no singular calls at all. Asserting only "the batch was called" would
/// pass on a loop that also calls the batch once.
@MainActor
final class UnhideBatchFanOutTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var spy: UnhideSpySyncClient!

    override func setUpWithError() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
        spy = UnhideSpySyncClient()
        manager.setSyncClient(spy, deviceId: "test-device")
    }

    override func tearDown() {
        spy = nil
        manager = nil
        context = nil
        container = nil
    }

    // MARK: - Fixture

    /// Three hidden episodes on one podcast, each with an audio URL — the shape
    /// the push path needs, since an episode with no `audioUrl` is skipped.
    private func hiddenEpisodes(count: Int) -> [Episode] {
        let podcast = Podcast(url: "https://feeds.example.com/show.xml", title: "Show")
        context.insert(podcast)
        return (1...count).map { index in
            let episode = Episode(
                guid: "guid-\(index)",
                title: "Episode \(index)",
                audioUrl: "https://cdn.example.com/ep\(index).mp3",
                podcast: podcast
            )
            context.insert(episode)
            return episode
        }
    }

    // MARK: - The fan-out

    func test_unhidingASelection_sendsOneBatch_notOneRequestPerEpisode() async throws {
        let episodes = hiddenEpisodes(count: 3)
        let expectedUrls = episodes.compactMap(\.audioUrl)
        XCTAssertEqual(expectedUrls.count, 3, "fixture must give every episode an audio URL")

        // Both push paths fulfil, so the wait ends whichever one runs — which is
        // what lets the assertions below name the wrong one instead of timing out.
        let pushed = expectation(description: "a push reached the client")
        pushed.assertForOverFulfill = false
        await spy.setPushExpectation(pushed)

        manager.unhideEpisodes(episodes)
        await fulfillment(of: [pushed], timeout: 5)

        let batches = await spy.batchCalls
        let singles = await spy.singleCalls

        XCTAssertTrue(
            singles.isEmpty,
            """
            \(singles.count) singular unhideEpisode call(s) were made. The selection is \
            fanning out one request per episode — this is the 665-request case the batch \
            form exists to remove.
            """
        )
        XCTAssertEqual(
            batches.count, 1,
            "expected exactly one batch request, got \(batches.count)"
        )
        XCTAssertEqual(
            batches.first, expectedUrls,
            "the one batch must carry every selected episode's audio URL, in order"
        )
    }

    /// An empty selection must not reach the network at all — the guard is
    /// already there for the local path, and a batch endpoint answers 400 to an
    /// empty array rather than shrugging.
    func test_unhidingNothing_sendsNoRequest() async throws {
        manager.unhideEpisodes([])

        let batches = await spy.batchCalls
        let singles = await spy.singleCalls
        XCTAssertTrue(batches.isEmpty && singles.isEmpty,
                      "an empty selection must not push")
    }
}

// MARK: - Spy

/// Records both unhide paths so a test can tell a batch from a fan-out.
private actor UnhideSpySyncClient: SyncClient {
    private(set) var singleCalls: [String] = []
    private(set) var batchCalls: [[String]] = []
    private var pushExpectation: XCTestExpectation?

    func setPushExpectation(_ expectation: XCTestExpectation) {
        pushExpectation = expectation
    }

    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: [], droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func deleteQueueItem(episodeUrl: String) async throws {}

    func unhideEpisode(episodeUrl: String) async throws {
        singleCalls.append(episodeUrl)
        pushExpectation?.fulfill()
    }

    func unhideEpisodes(_ episodeUrls: [String]) async throws {
        batchCalls.append(episodeUrls)
        pushExpectation?.fulfill()
    }
}

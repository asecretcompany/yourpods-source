import XCTest
import SwiftData
@testable import YourPods

/// `PodcastManager.refreshAllFeeds()` — the step the gPodder audit found the time
/// actually goes to. Two defects, both invisible to every existing test because
/// they only appear when a feed is *slow* rather than broken.
///
/// 1. **A batch barrier, not a window.** The fetch loop strode through the
///    subscriptions in fixed groups of `maxConcurrentFetches` and drained each
///    group fully before starting the next. Every group therefore cost its
///    slowest member: nine feeds answering in 300ms bought nothing while the
///    tenth held the barrier. Across a 200-subscription library that is twenty
///    serial rounds.
/// 2. **A cancelled refresh threw away everything it had fetched.** A
///    `BGAppRefreshTask` gets ~30 seconds. When it expired, every fetched feed
///    was discarded unapplied — bytes downloaded, nothing saved — and the
///    orchestrator then skipped the remaining steps. Sync appeared to work when
///    the user was watching and silently no-op in the background.
///
/// The cancellation *gate* is not the defect and must stay: a write straddling
/// suspension is a 0xDEAD10CC kill. What has to change is that progress made
/// before the gate is already durable when it fires.
@MainActor
final class RefreshAllFeedsWindowTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var fetcher: GatedFeedFetcher!

    private let testProfileId = "test-profile-refresh-window"
    private let feedCount = 25

    private func feedURL(_ i: Int) -> String { "https://window-test-\(i).example.com/feed" }

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

        fetcher = GatedFeedFetcher(othersExpected: feedCount - 1)
        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)

        for i in 0..<feedCount {
            let podcast = Podcast(url: feedURL(i), title: "Window \(i)")
            context.insert(podcast)
            manager.associateWithCurrentProfile(url: feedURL(i))
        }
        try! context.save()
        manager.loadSubscriptions()
        XCTAssertEqual(manager.subscriptions.count, feedCount, "precondition: \(feedCount) subscriptions")
    }

    override func tearDown() async throws {
        fetcher?.release()
        clearTestDefaults()
        manager = nil
        fetcher = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        var keys = ["activeProfileId", "subscriptionUrls_\(testProfileId)",
                    "pendingSubscriptionAdds_\(testProfileId)",
                    "pendingSubscriptionFetches_\(testProfileId)",
                    "pendingSubscriptionRemovals_\(testProfileId)"]
        keys.append(contentsOf: (0..<feedCount).map { "subscriptionUrls_\($0)" })
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }

    private func storedEpisodeCount() -> Int {
        context.refreshAllFromStore()
        return (try? context.fetchCount(FetchDescriptor<Episode>())) ?? 0
    }

    // MARK: - 1. One slow feed must not hold up the rest

    /// One feed is held open for the whole test. With `maxConcurrentFetches == 10`
    /// and a strided batch barrier, feeds 10…24 cannot even *start* until it
    /// returns, so at most 9 others can complete and this expectation times out.
    /// With a sliding window the held feed occupies one slot and the other nine
    /// churn through the remaining 24.
    func test_refreshAllFeeds_doesNotHoldLaterFeedsBehindOneSlowFeed() async {
        let refresh = Task { _ = await manager.refreshAllFeeds() }

        await fulfillment(of: [fetcher.othersDone], timeout: 20)

        fetcher.release()
        await refresh.value

        XCTAssertEqual(fetcher.fetched.count, feedCount,
                       "every subscription should still be fetched exactly once")
    }

    // MARK: - 2. A cancelled refresh keeps what it already fetched

    /// The `BGAppRefreshTask` expiry case. Cancellation lands after most feeds
    /// have come back but before the run finishes. Everything fetched up to that
    /// point has to already be in the store — otherwise a large library never
    /// completes a background refresh and simply never updates.
    func test_refreshAllFeeds_keepsWhatItFetched_whenCancelledMidRun() async {
        XCTAssertEqual(storedEpisodeCount(), 0, "precondition: no episodes yet")

        // `Episode` is a non-Sendable SwiftData model, so the task hands back only the fact the
        // test asserts on (whether the cancelled refresh returned any new episodes).
        let refresh = Task { await manager.refreshAllFeeds().isEmpty }

        await fulfillment(of: [fetcher.othersDone], timeout: 20)
        refresh.cancel()
        fetcher.release()

        let returnedNoNewEpisodes = await refresh.value
        XCTAssertTrue(returnedNoNewEpisodes,
                      "a cancelled refresh must not feed auto-queue/auto-download")

        XCTAssertFalse(
            fetcher.invalidated.isEmpty,
            """
            The feeds fetched but never committed still have an ETag recorded against \
            them. Unless it is revoked they answer 304 on the next refresh, fetchFeed \
            returns nil, this code reads that as "unchanged", and those episodes are \
            lost for good — the same discard bug, one layer down.
            """
        )

        XCTAssertGreaterThan(
            storedEpisodeCount(), 0,
            """
            Every feed fetched before the cancellation was discarded unapplied. \
            On a library too large to finish inside the background budget this \
            repeats forever: the app downloads every feed, saves none of them, \
            and skips episode-action sync on the way out.
            """
        )
        let committed = (try? context.fetch(FetchDescriptor<Episode>())) ?? []
        XCTAssertEqual(committed.filter { $0.pendingDiscoveryData != nil }.count, committed.count,
                       "every committed discovery must remain owed when cancellation skips processing")
        XCTAssertTrue(committed.allSatisfy { $0.pendingDiscoveryOwnerKey != nil },
                      "the captured discovery owner must be committed with the episode")
    }
}

// MARK: - Gated fake

/// A `FeedFetching` fake that holds open whichever feed it is asked for *first* and
/// releases it only when the test says so.
///
/// Gating the first arrival rather than a named URL is what makes this deterministic:
/// `PodcastManager.subscriptions` comes back from an unsorted `FetchDescriptor`, so
/// pinning a URL would sometimes place the slow feed in the last batch — where a
/// strided batch barrier happens to let enough of the others through to look like a
/// sliding window. Gating the first arrival puts it in the first batch every time.
///
/// Blocking on a continuation rather than a sleep keeps the class deterministic and
/// inside the Smoke plan.
private final class GatedFeedFetcher: FeedFetching, @unchecked Sendable {
    let othersExpected: Int
    let othersDone: XCTestExpectation

    private let lock = NSLock()
    private var gatedURL: String?
    private var continuation: CheckedContinuation<Void, Never>?
    private var isReleased = false
    private var _fetched: [String] = []
    private var _invalidated: [String] = []

    init(othersExpected: Int) {
        self.othersExpected = othersExpected
        self.othersDone = XCTestExpectation(description: "all \(othersExpected) non-gated feeds fetched")
        self.othersDone.assertForOverFulfill = false
    }

    var fetched: [String] {
        lock.lock(); defer { lock.unlock() }
        return _fetched
    }

    /// Defined on the fake rather than inherited from the protocol extension's no-op —
    /// which is the point. If the production signature ever drifts from the requirement,
    /// the call silently falls back to the default and this stays empty.
    var invalidated: [String] {
        lock.lock(); defer { lock.unlock() }
        return _invalidated
    }

    func invalidateValidators(for urls: [String]) async {
        lock.withLock { _invalidated.append(contentsOf: urls) }
    }

    func release() {
        lock.lock()
        isReleased = true
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume()
    }

    func fetchFeed(
        url feedUrl: String,
        authHeader: String?
    ) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        let claimsGate = lock.withLock {
            let claims = (gatedURL == nil && !isReleased)
            if claims { gatedURL = feedUrl }
            return claims
        }

        if claimsGate {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                lock.lock()
                if isReleased {
                    lock.unlock()
                    cont.resume()
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        }

        let others = lock.withLock {
            _fetched.append(feedUrl)
            let gated = gatedURL
            return _fetched.filter { $0 != gated }.count
        }

        if others >= othersExpected { othersDone.fulfill() }

        var parsed = ParsedPodcast()
        parsed.title = "Window feed"
        var episode = ParsedEpisode()
        episode.guid = "\(feedUrl)#ep-1"
        episode.title = "Episode for \(feedUrl)"
        episode.audioUrl = "\(feedUrl)/ep-1.mp3"
        return (podcast: parsed, episodes: [episode])
    }
}

import XCTest
import SwiftData
@testable import YourPods

/// Tests for `CurrentEpisodeResolutionCache`, which backs
/// `NowPlayingBar.currentEpisode`.
///
/// Before this fix, `NowPlayingBar.currentEpisode` was a plain computed
/// property that called `EpisodeDetailSheetHelper.resolveEpisodeForDisplay`
/// — an O(podcasts × episodes) linear scan of every subscription — on every
/// read. `NowPlayingBar.body` re-evaluates at 2Hz (it reads
/// `playerManager.currentPosition` for the seek bar/time labels), and
/// `currentEpisode` is read from nine call sites within that body (context
/// menu Details/Hide, title tap, the hide accessibility action's label AND
/// its handler, the overflow menu's Details/Hide, and the Share submenu's
/// three `episodeLink` reads) — so a single body pass could re-run the scan
/// up to nine times, and every ~0.5s tick, on every tab, whether or not the
/// episode ever changed.
///
/// The fix: resolve once per `currentEpisodeGuid` CHANGE via this cache
/// (`CurrentEpisodeResolutionCache`, held in `@State`), not once per read.
final class CurrentEpisodeResolutionCacheTests: XCTestCase {

    // MARK: - Core cache contract

    func test_repeatedReadsForSameGuid_resolveOnlyOnce() {
        // Given: a cache and a spy resolver standing in for the expensive scan
        let cache = CurrentEpisodeResolutionCache()
        var resolveCallCount = 0
        let episode = Episode(guid: "ep-1", title: "Now Playing")
        let spyResolve: () -> Episode? = {
            resolveCallCount += 1
            return episode
        }

        // When: simulating repeated per-tick reads for the SAME guid — e.g.
        // nine call sites per body pass, across several 2Hz position ticks
        for _ in 0..<27 {
            _ = cache.episode(forGuid: "ep-1", resolve: spyResolve)
        }

        // Then: the resolver ran exactly once — not 27 times
        XCTAssertEqual(resolveCallCount, 1,
                       "REGRESSION: resolving the current episode on every read re-scans " +
                       "every subscription's episodes; it must resolve once per episode change and " +
                       "be served from cache on every other read")
    }

    func test_guidChange_triggersFreshResolution() {
        // Given: a cache primed with episode A
        let cache = CurrentEpisodeResolutionCache()
        var resolveCallCount = 0
        let episodeA = Episode(guid: "ep-A", title: "A")
        let episodeB = Episode(guid: "ep-B", title: "B")

        // When: reading A twice (should hit cache the 2nd time), then
        // switching to a genuinely different episode B
        let result1 = cache.episode(forGuid: "ep-A") { resolveCallCount += 1; return episodeA }
        let result2 = cache.episode(forGuid: "ep-A") { resolveCallCount += 1; return episodeA }
        let result3 = cache.episode(forGuid: "ep-B") { resolveCallCount += 1; return episodeB }

        // Then: exactly two resolutions happened — one per DISTINCT guid
        XCTAssertEqual(resolveCallCount, 2,
                       "A genuine episode change must trigger a fresh resolution")
        XCTAssertEqual(result1?.guid, "ep-A")
        XCTAssertEqual(result2?.guid, "ep-A")
        XCTAssertEqual(result3?.guid, "ep-B")
    }

    func test_nilGuid_clearsCacheAndDoesNotResolve() {
        // Given: a cache primed with an episode
        let cache = CurrentEpisodeResolutionCache()
        var resolveCallCount = 0
        let episode = Episode(guid: "ep-1", title: "A")
        _ = cache.episode(forGuid: "ep-1") { resolveCallCount += 1; return episode }

        // When: nothing is playing (nil guid — the outer `if let item =
        // audioManager.currentItem` in NowPlayingBar.body would be false, but
        // guard this at the cache level too)
        let resultNil = cache.episode(forGuid: nil) { resolveCallCount += 1; return episode }

        // Then: nil without invoking the resolver, and the stale cache is cleared
        XCTAssertNil(resultNil, "Nothing playing (nil guid) must resolve to nil")
        XCTAssertEqual(resolveCallCount, 1, "A nil guid must not invoke the resolver")

        // And: returning to "ep-1" afterward resolves fresh (not the stale entry)
        let resultAgain = cache.episode(forGuid: "ep-1") { resolveCallCount += 1; return episode }
        XCTAssertEqual(resultAgain?.guid, "ep-1")
        XCTAssertEqual(resolveCallCount, 2, "Re-priming after a nil-guid clear must resolve again")
    }

    // MARK: - EDGE: resolver returning nil must NOT be cached as a permanent negative

    func test_EDGE_resolverReturningNil_retriesOnNextRead() {
        // Given: a resolver that cannot (yet) find the episode — e.g. a cold
        // launch where `body` evaluates before subscriptions/SwiftData have
        // loaded and the QueueItem fallback hasn't resolved either.
        //
        // This must NOT be cached as a permanent negative: caching a nil
        // result against a guid that later becomes resolvable (data finishes
        // loading; the guid itself never changed) would strand the mini
        // player with no Details/Hide/Share for the rest of that episode's
        // playback — a regression versus the pre-fix behavior, which
        // re-resolved on every 2Hz tick and so self-healed automatically the
        // moment the data arrived.
        let cache = CurrentEpisodeResolutionCache()
        var resolveCallCount = 0

        let result1 = cache.episode(forGuid: "ep-missing") { resolveCallCount += 1; return nil }
        let result2 = cache.episode(forGuid: "ep-missing") { resolveCallCount += 1; return nil }

        XCTAssertNil(result1)
        XCTAssertNil(result2)
        XCTAssertEqual(resolveCallCount, 2,
                       "REGRESSION GUARD: a nil resolution must retry on the next read for the same " +
                       "guid — an episode that is only transiently unresolvable (data not loaded yet) " +
                       "must recover once it becomes resolvable, not stay stuck at nil for the rest of playback")
    }

    func test_EDGE_resolverEventuallySucceeding_isCachedOnceItDoes() {
        // Given: the same guid, where the resolver fails twice (data not
        // loaded yet) then succeeds (data arrived) — simulating cold-launch
        // subscriptions finishing their load partway through a 2Hz tick loop.
        let cache = CurrentEpisodeResolutionCache()
        var resolveCallCount = 0
        let episode = Episode(guid: "ep-1", title: "Now Loaded")
        let resolver: () -> Episode? = {
            resolveCallCount += 1
            return resolveCallCount < 3 ? nil : episode
        }

        let result1 = cache.episode(forGuid: "ep-1", resolve: resolver) // miss — nil
        let result2 = cache.episode(forGuid: "ep-1", resolve: resolver) // miss — nil
        let result3 = cache.episode(forGuid: "ep-1", resolve: resolver) // miss — succeeds
        let result4 = cache.episode(forGuid: "ep-1", resolve: resolver) // HIT — served from cache

        XCTAssertNil(result1)
        XCTAssertNil(result2)
        XCTAssertEqual(result3?.guid, "ep-1")
        XCTAssertEqual(result4?.guid, "ep-1")
        XCTAssertEqual(resolveCallCount, 3,
                       "Once a resolution succeeds, subsequent reads for the same guid must be " +
                       "served from cache — only a successful resolution is memoized, not the retries leading up to it")
    }
}

// MARK: - SwiftData object-lifetime regression (Critical review finding)

/// Regression tests using a REAL `ModelContainer`, in the shape of
/// `DeletedModelAccessCrashTests`.
///
/// `Podcast.episodes` cascade-deletes (`Podcast.swift`), and
/// `PodcastManager.removeSubscription` (the Unsubscribe action) deletes the
/// podcast and saves without touching playback — an episode from the
/// just-unsubscribed podcast can keep playing, with `currentEpisodeGuid`
/// unchanged, while `CurrentEpisodeResolutionCache` is still holding the very
/// `Episode` reference that gets marked `isDeleted`. The next body pass reads
/// a `@Persisted` property on it (e.g. the Hide accessibility action's
/// `.guid` read, evaluated unconditionally every body pass — no tap or
/// VoiceOver required) and traps in `_FullFutureBackingData.getValue` — the
/// same uncatchable crash class `DeletedModelAccessCrashTests` already
/// documents for `EpisodeActionSyncService`.
///
/// A `transientEpisode` (the non-subscribed/search fallback,
/// `EpisodeDetailSheetHelper.transientEpisode`) is never inserted into any
/// `ModelContext`, so it ALSO has `modelContext == nil` forever — identical to
/// a deleted-and-saved model. The cache's guard must therefore distinguish
/// "always was transient" (still valid) from "was persisted and is now gone"
/// (invalid) using `isDeleted` alone, not `modelContext != nil` — see
/// `CurrentEpisodeResolutionCache.episode(forGuid:resolve:)`'s doc comment.
@MainActor
final class CurrentEpisodeResolutionCacheDeletedModelTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        try await super.setUp()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
    }

    override func tearDown() async throws {
        context = nil
        container = nil
        try await super.tearDown()
    }

    /// One podcast with one episode, already persisted.
    @discardableResult
    private func insertPodcastWithEpisode(feed: String, guid: String) -> (podcast: Podcast, episode: Episode) {
        let podcast = Podcast(url: feed, title: "Test Pod")
        let episode = Episode(guid: guid, title: "Ep 1", audioUrl: "\(feed)/\(guid).mp3", durationSeconds: 3600)
        episode.podcast = podcast
        podcast.episodes.append(episode)
        context.insert(podcast)
        try! context.save()
        return (podcast, episode)
    }

    // MARK: - Critical: a cached persisted episode must not be vended after deletion

    func test_CRITICAL_cachedPersistedEpisode_deletedAndSaved_isNotVendedAgain() {
        // Given: a real, persisted Episode, cached after resolving once —
        // exactly what NowPlayingBar.resolveCurrentEpisode() → episodes(withGuids:)
        // would hand the cache while the episode is playing.
        let (podcast, episode) = insertPodcastWithEpisode(
            feed: "https://example.com/deleted-mid-playback",
            guid: "ep-deleted-1"
        )
        let cache = CurrentEpisodeResolutionCache()
        var resolveCallCount = 0
        let firstResult = cache.episode(forGuid: "ep-deleted-1") {
            resolveCallCount += 1
            return episode
        }
        XCTAssertTrue(firstResult === episode, "Precondition: the cache holds the real persisted instance")
        XCTAssertEqual(resolveCallCount, 1)

        // When: the podcast is unsubscribed elsewhere in the app —
        // PodcastManager.removeSubscription's exact shape — cascade-deleting
        // the episode, WITHOUT playback or currentEpisodeGuid changing.
        context.delete(podcast)
        try! context.save()

        // Then: the very next read must NOT hand back the deleted instance —
        // it must be treated as a cache miss and re-resolved instead. A
        // resolver that (correctly, post-unsubscribe) can no longer find a
        // live candidate falls through to nil/transient — the crucial thing
        // is that the DEAD object is never returned again.
        let secondResult = cache.episode(forGuid: "ep-deleted-1") {
            resolveCallCount += 1
            return nil // simulates episodes(withGuids:) now finding nothing live
        }

        XCTAssertEqual(resolveCallCount, 2,
                       "REGRESSION GUARD (Critical): a deleted episode must not be served from cache — " +
                       "the cache must detect isDeleted and re-resolve rather than vend the dead object")
        XCTAssertNil(secondResult)
        XCTAssertFalse(secondResult === episode,
                        "Must never hand back the deleted instance under any circumstance")
    }

    // MARK: - Guard-against-the-guard: a transient episode must stay cached

    func test_cachedTransientEpisode_staysServedFromCache_notTreatedAsInvalid() {
        // Given: a genuinely transient Episode — never inserted into ANY
        // ModelContext, exactly as EpisodeDetailSheetHelper.transientEpisode
        // produces for a non-subscribed (e.g. search) episode. This has
        // modelContext == nil forever, identical to a deleted-and-saved model.
        let queueItem = QueueItem(
            id: "ep-transient-1",
            title: "Search Episode",
            podcastTitle: "Unsubscribed Pod",
            audioUrl: "https://cdn.example.com/ep.mp3",
            artworkUrl: nil,
            durationSeconds: 1800,
            podcastUrl: "https://example.com/unsubscribed-feed",
            pubDate: nil
        )
        let transient = EpisodeDetailSheetHelper.transientEpisode(fromQueueItem: queueItem, guid: "ep-transient-1")
        XCTAssertNotNil(transient, "Precondition: the fallback must actually produce a transient episode")
        XCTAssertNil(transient?.modelContext, "Precondition: transient episodes are never inserted into a context")
        XCTAssertFalse(transient?.isDeleted ?? true, "Precondition: a transient episode was never deleted")

        let cache = CurrentEpisodeResolutionCache()
        var resolveCallCount = 0
        let spyResolve: () -> Episode? = {
            resolveCallCount += 1
            return transient
        }

        // When: read repeatedly, simulating several 2Hz ticks with the same
        // transient episode still playing.
        for _ in 0..<10 {
            _ = cache.episode(forGuid: "ep-transient-1", resolve: spyResolve)
        }

        // Then: served from cache — NOT re-resolved on every read. This is
        // the guard-against-the-guard: it fails if a future change reinstates
        // a naive `modelContext != nil` requirement (transient episodes would
        // then always miss), silently reintroducing per-tick cost for every
        // non-subscribed/search episode.
        XCTAssertEqual(resolveCallCount, 1,
                       "A transient (never-persisted) episode must still be served from cache across " +
                       "repeated reads — guarding against deleted models must not reject valid transient ones")
    }
}

import XCTest
import SwiftData
@testable import YourPods

// MARK: - Hidden State Observation Tests

/// Hiding an episode has to *invalidate the views that filter on it*, not only
/// record the hide.
///
/// Before the hidden/played separation, `setHidden` wrote `episode.isPlayed`
/// on the `@Model` Episode, and every list that excluded hidden episodes read
/// `isPlayed` while building its body. That write was doing two jobs at once:
/// it carried the exclusion signal *and*, being an Observation-tracked write,
/// it re-ran the filter. Moving hidden-ness into its own store kept the first
/// job and silently dropped the second — the episode was hidden on disk and
/// still on screen until an unrelated refresh happened to re-run the filter.
///
/// So these tests do not assert that `isHidden` returns true; `HiddenEpisodesTests`
/// covers that, and it stayed green through the whole regression. They assert
/// that a reader tracking `isHidden` is told to look again — the property the
/// old implementation had by accident and the new one has to have on purpose.
@MainActor
final class HiddenStateObservationTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "hiddenEpisodeGuids")
        // Pending-push records are DURABLE and profile-scoped, and a `.serverDelta`
        // apply skips any guid still pending. A record left by an earlier test class
        // therefore turns this one's applies into silent no-ops — the failure surfaces
        // wherever it lands next, pointing away from the cause. Cleared by PREFIX because
        // the key is scoped by profile id, which differs per test.
        for pendingKey in UserDefaults.standard.dictionaryRepresentation().keys
        where pendingKey.hasPrefix("pendingHiddenPushes_") || pendingKey.hasPrefix("pendingFavoritePushes_") {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }
        UserDefaults.standard.removeObject(forKey: "episodeActionMap")

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        podcastManager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "hiddenEpisodeGuids")
        // Pending-push records are DURABLE and profile-scoped, and a `.serverDelta`
        // apply skips any guid still pending. A record left by an earlier test class
        // therefore turns this one's applies into silent no-ops — the failure surfaces
        // wherever it lands next, pointing away from the cause. Cleared by PREFIX because
        // the key is scoped by profile id, which differs per test.
        for pendingKey in UserDefaults.standard.dictionaryRepresentation().keys
        where pendingKey.hasPrefix("pendingHiddenPushes_") || pendingKey.hasPrefix("pendingFavoritePushes_") {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }
        UserDefaults.standard.removeObject(forKey: "episodeActionMap")
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - Hide / unhide from the UI

    func test_hidingAnEpisode_invalidatesReadersOfIsHidden() async {
        let episode = makeSubscribedEpisode()

        await assertInvalidatesTrackedReaders(
            of: episode,
            when: { _ = await self.podcastManager.toggleHidden(episode: episode).value },
            "Hiding an episode left every list that filters on isHidden tracking nothing, "
            + "so the episode stayed on screen until an unrelated refresh re-ran the filter."
        )
    }

    func test_unhidingAnEpisode_invalidatesReadersOfIsHidden() async {
        let episode = makeSubscribedEpisode()
        _ = await podcastManager.toggleHidden(episode: episode).value
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episode.guid),
                      "Precondition: the episode is hidden before we unhide it")

        await assertInvalidatesTrackedReaders(
            of: episode,
            when: { _ = await self.podcastManager.toggleHidden(episode: episode).value },
            "Unhiding has the same invalidation requirement as hiding — the episode has to "
            + "come back into the list without waiting for an unrelated refresh."
        )
    }

    // MARK: - The batch path (sync pulls, auto-hide on subscribe)

    /// `applyHiddenChanges` is what a sync pull and the first-subscribe sweep
    /// both go through, so a hide arriving from another device has to invalidate
    /// too — that one has no local gesture to blame the stale row on.
    func test_batchHiddenChanges_invalidateReadersOfIsHidden() async {
        let episode = makeSubscribedEpisode()

        await assertInvalidatesTrackedReaders(
            of: episode,
            when: {
                self.podcastManager.episodeActionSync.applyHiddenChanges([
                    HiddenStateChange(guid: episode.guid, hidden: true)
                ], origin: .serverDelta)
            },
            "A hide pulled from the server updated the store but told no reader to look again."
        )
    }

    // MARK: - Helpers

    /// Fails unless `mutate` fires the Observation change handler for a reader
    /// whose tracked scope read `isHidden(guid:)` — the read every episode list
    /// performs while building its body.
    private func assertInvalidatesTrackedReaders(
        of episode: Episode,
        when mutate: () async -> Void,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let invalidated = expectation(description: "Observation change handler fires")
        withObservationTracking {
            _ = podcastManager.episodeActionSync.isHidden(guid: episode.guid)
        } onChange: {
            invalidated.fulfill()
        }

        await mutate()

        // `onChange` fires synchronously, inside the mutation, so a satisfied
        // expectation is already satisfied by the time we get here: this
        // returns immediately when it fired and fails fast when it never will.
        if await XCTWaiter.fulfillment(of: [invalidated], timeout: 1) != .completed {
            XCTFail(message, file: file, line: line)
        }
    }

    private func makeSubscribedEpisode() -> Episode {
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Pod")
        let episode = Episode(
            guid: "ep-0",
            title: "Episode 0",
            audioUrl: "https://example.com/ep-0.mp3",
            pubDate: Date()
        )
        episode.podcast = podcast
        podcast.episodes = [episode]
        context.insert(podcast)
        context.insert(episode)
        podcastManager.subscriptions = [podcast]
        XCTAssertNoThrow(try context.save())
        return episode
    }
}

// MARK: - Hidden State Persistence Wiring

/// The hidden set is only as durable as the call that reads it back.
///
/// `EpisodeActionSyncService.loadHiddenGuids()` was written the day the hidden
/// set was, and never called from the app — the only caller was a test, which
/// stayed green while every hidden episode reappeared at the next launch. That
/// was survivable for as long as hiding also wrote `Episode.isPlayed`: SwiftData
/// persisted the flag, the lists filtered on it, and the model was quietly
/// carrying the state this set was supposed to carry. Separating the two axes
/// took the understudy away.
///
/// Two failure modes, so two tests: a call site that does not exist, and a
/// forwarding method that does not forward.
@MainActor
final class HiddenStatePersistenceWiringTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "hiddenEpisodeGuids")
        // Pending-push records are DURABLE and profile-scoped, and a `.serverDelta`
        // apply skips any guid still pending. A record left by an earlier test class
        // therefore turns this one's applies into silent no-ops — the failure surfaces
        // wherever it lands next, pointing away from the cause. Cleared by PREFIX because
        // the key is scoped by profile id, which differs per test.
        for pendingKey in UserDefaults.standard.dictionaryRepresentation().keys
        where pendingKey.hasPrefix("pendingHiddenPushes_") || pendingKey.hasPrefix("pendingFavoritePushes_") {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "hiddenEpisodeGuids")
        // Pending-push records are DURABLE and profile-scoped, and a `.serverDelta`
        // apply skips any guid still pending. A record left by an earlier test class
        // therefore turns this one's applies into silent no-ops — the failure surfaces
        // wherever it lands next, pointing away from the cause. Cleared by PREFIX because
        // the key is scoped by profile id, which differs per test.
        for pendingKey in UserDefaults.standard.dictionaryRepresentation().keys
        where pendingKey.hasPrefix("pendingHiddenPushes_") || pendingKey.hasPrefix("pendingFavoritePushes_") {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }
        context = nil
        container = nil
        try await super.tearDown()
    }

    /// The startup path must restore the hidden set, beside the other persisted
    /// state it restores. This is the test that would have caught the original
    /// bug: the loader existed, worked, and was never called.
    func test_appStartup_restoresTheHiddenSet() throws {
        let source = try String(contentsOf: Self.appSourceURL, encoding: .utf8)

        XCTAssertTrue(
            source.contains("loadHiddenGuids()"),
            "YourPodsApp never restores the hidden set. Hidden-ness lives only in "
            + "that persisted set now that hiding no longer writes Episode.isPlayed, "
            + "so without this call every hide expires when the app quits."
        )
        XCTAssertTrue(
            source.contains("podcast.loadActionMap()"),
            "Precondition: the startup restore block is still where this test expects it. "
            + "If loadActionMap moved, move the hidden-set restore with it."
        )
    }

    /// …and the method that call reaches must actually forward, or the scan
    /// above would be pinning a no-op.
    func test_theManagerForwardsTheLoadToTheService() {
        let podcastManager = PodcastManager(modelContext: context)
        podcastManager.episodeActionSync.setHidden(guid: "ep-1", hidden: true)
        podcastManager.episodeActionSync.persistHiddenGuids()

        // A relaunch: a manager that has never seen the hide.
        let relaunched = PodcastManager(modelContext: context)
        XCTAssertFalse(relaunched.episodeActionSync.isHidden(guid: "ep-1"),
                       "Precondition: constructing a manager does not itself restore the set")

        relaunched.loadHiddenGuids()

        XCTAssertTrue(relaunched.episodeActionSync.isHidden(guid: "ep-1"),
                      "PodcastManager.loadHiddenGuids must reach the service's set")
    }

    private static var appSourceURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // YourPodsTests/
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("YourPods/YourPods/YourPodsApp.swift")
    }
}

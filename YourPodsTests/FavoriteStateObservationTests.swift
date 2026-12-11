import XCTest
import SwiftData
@testable import YourPods

// MARK: - Favorite State Observation Tests

/// Favoriting an episode has to *invalidate the views that filter on it*, not
/// only record the star.
///
/// This is the same claim `HiddenStateObservationTests` makes, and it is written
/// separately rather than parameterised alongside it because the two states are
/// deliberately independent axes — conflating them in a test is how they get
/// conflated in the code.
///
/// The failure mode being guarded is specific and has already shipped once here
/// under a different name: state that lives on a plain `Set` in a class SwiftUI
/// does not observe keeps *working* (the predicate returns the right answer)
/// while silently no longer telling anyone to look again. The star lands on
/// disk and the row does not change until an unrelated refresh happens to re-run
/// the filter.
///
/// So these tests do not assert that `isFavorite` returns true — `FavoriteEpisodesStoreTests`
/// covers that, and that assertion would stay green through the entire
/// regression. They assert that a reader tracking `isFavorite` is told to look
/// again.
@MainActor
final class FavoriteStateObservationTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "favoriteEpisodeGuids")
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
        UserDefaults.standard.removeObject(forKey: "favoriteEpisodeGuids")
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

    // MARK: - Star / unstar from the UI

    func test_favoritingAnEpisode_invalidatesReadersOfIsFavorite() {
        let episode = makeSubscribedEpisode()

        assertInvalidatesTrackedReaders(
            of: episode,
            when: { self.podcastManager.toggleFavorite(episode: episode) },
            "Starring an episode left every row and list that filters on isFavorite tracking "
            + "nothing, so the star did not appear until an unrelated refresh."
        )
    }

    func test_unfavoritingAnEpisode_invalidatesReadersOfIsFavorite() {
        let episode = makeSubscribedEpisode()
        podcastManager.toggleFavorite(episode: episode)
        XCTAssertTrue(podcastManager.episodeActionSync.isFavorite(guid: episode.guid),
                      "Precondition: the episode is favorited before we unfavorite it")

        assertInvalidatesTrackedReaders(
            of: episode,
            when: { self.podcastManager.toggleFavorite(episode: episode) },
            "Unstarring has the same invalidation requirement as starring — the episode has "
            + "to leave the Favorites list without waiting for an unrelated refresh."
        )
    }

    // MARK: - The batch path (sync pulls)

    /// A star arriving from another device has no local gesture to blame a stale
    /// row on, so the batch path has to invalidate too.
    func test_batchFavoriteChanges_invalidateReadersOfIsFavorite() {
        let episode = makeSubscribedEpisode()

        assertInvalidatesTrackedReaders(
            of: episode,
            when: {
                self.podcastManager.episodeActionSync.applyFavoriteChanges([
                    FavoriteStateChange(guid: episode.guid, favorited: true)
                ], origin: .serverDelta)
            },
            "A star pulled from the server updated the store but told no reader to look again."
        )
    }

    // MARK: - The two axes stay independent

    /// Favorited and hidden are separate axes. This is the regression class the
    /// hidden/played separation was created to fix, re-asserted for the new pair
    /// so the next state does not get folded into an existing boolean.
    func test_favoriting_doesNotHideTheEpisode() {
        let episode = makeSubscribedEpisode()

        podcastManager.toggleFavorite(episode: episode)

        XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: episode.guid),
                       "Starring an episode also hid it — the two axes are sharing a write.")
    }

    func test_hiding_doesNotUnfavoriteTheEpisode() async {
        let episode = makeSubscribedEpisode()
        podcastManager.toggleFavorite(episode: episode)

        XCTAssertNoThrow(try context.save())
        let hidden = await podcastManager.toggleHidden(episode: episode).value
        XCTAssertTrue(hidden)

        XCTAssertTrue(podcastManager.episodeActionSync.isFavorite(guid: episode.guid),
                      "Hiding an episode cleared its star — the two axes are sharing a write.")
    }

    /// A favorited episode that is also played must stay favorited. Marking
    /// played is the highest-traffic write in the app; if it touches the star,
    /// the Favorites list empties itself as the user listens.
    func test_markingPlayed_doesNotUnfavoriteTheEpisode() {
        let episode = makeSubscribedEpisode()
        podcastManager.toggleFavorite(episode: episode)

        episode.isPlayed = true

        XCTAssertTrue(podcastManager.episodeActionSync.isFavorite(guid: episode.guid),
                      "Marking an episode played cleared its star, so the Favorites list "
                      + "empties itself as the user listens.")
    }

    // MARK: - Helpers

    /// Fails unless `mutate` fires the Observation change handler for a reader
    /// whose tracked scope read `isFavorite(guid:)` — the read every episode row
    /// performs while drawing its star.
    private func assertInvalidatesTrackedReaders(
        of episode: Episode,
        when mutate: () -> Void,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let invalidated = expectation(description: "Observation change handler fires")
        withObservationTracking {
            _ = podcastManager.episodeActionSync.isFavorite(guid: episode.guid)
        } onChange: {
            invalidated.fulfill()
        }

        mutate()

        wait(for: [invalidated], timeout: 1.0)
    }

    private func makeSubscribedEpisode() -> Episode {
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Test Podcast")
        context.insert(podcast)
        let episode = Episode(guid: "episode-guid-1", title: "Test Episode")
        episode.podcast = podcast
        podcast.episodes.append(episode)
        context.insert(episode)
        return episode
    }
}

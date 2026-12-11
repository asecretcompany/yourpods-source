import XCTest
import SwiftData
@testable import YourPods

// MARK: - Hidden / Played Separation Tests

/// Hiding an episode is a *visibility* decision; playing one is a *listening*
/// fact. The app conflated them: every hide path wrote `Episode.isPlayed = true`
/// (`EpisodeActionSyncService.setHidden`), so the on-by-default first-subscribe
/// sweep (`autoHideOldEpisodes`, `SettingsManager.autoHideOldEpisodes` defaults
/// to `true` with `autoHideKeepRecentCount` 3) reported a brand-new 360-episode
/// subscription as "357 played" — episodes the user had never opened.
///
/// These tests pin the two axes apart:
///  - hiding must not write played state
///  - visibility must key off hidden-ness, not off the played flag standing in
///    for it
@MainActor
final class HiddenPlayedSeparationTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!

    /// Built on demand, not in `setUp`.
    ///
    /// `PodcastManager.init` stands up a `SyncStore` against the real on-disk
    /// store URL together with a raw-write health probe, so constructing one
    /// puts genuine SQLite contention into the parallel test pool. The pure
    /// `EpisodeVisibility` cases below need no manager at all, and building one
    /// for them was enough to knock `SubscriptionDriftTests` over when the two
    /// classes ran concurrently.
    private var _podcastManager: PodcastManager?
    private var podcastManager: PodcastManager {
        if let m = _podcastManager { return m }
        let m = PodcastManager(modelContext: context)
        _podcastManager = m
        return m
    }

    private static let defaultsKeys = [
        "hiddenEpisodeGuids", "episodeActionMap",
        "autoHideOldEpisodes", "autoHideKeepRecentCount",
        "hidePlayedEpisodes",
    ]

    override func setUp() async throws {
        try await super.setUp()
        Self.defaultsKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
    }

    override func tearDown() async throws {
        Self.defaultsKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        _podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    /// Episode-action service with no sync client and no real store behind it.
    private func makeService(subscriptions: [Podcast]) -> EpisodeActionSyncService {
        EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { subscriptions },
            syncClientProvider: { nil },
            profileIdProvider: { nil },
            deviceIdProvider: { "test-device" }
        )
    }

    /// Podcast with `episodeCount` episodes, newest first: `ep-0` is today,
    /// `ep-1` yesterday, and so on.
    @discardableResult
    private func makePodcast(episodeCount: Int) -> (Podcast, [Episode]) {
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Pod")
        var episodes: [Episode] = []
        for i in 0..<episodeCount {
            let ep = Episode(guid: "ep-\(i)", title: "Episode \(i)")
            ep.pubDate = Calendar.current.date(byAdding: .day, value: -i, to: Date())
            ep.podcast = podcast
            episodes.append(ep)
        }
        podcast.episodes = episodes
        context.insert(podcast)
        for ep in episodes { context.insert(ep) }
        return (podcast, episodes)
    }

    // MARK: - Hiding must not write played state

    /// The reported bug, reduced: subscribing to a 10-episode feed with
    /// keepRecent 3 must hide 7 episodes and mark *none* of them played.
    func test_autoHideOnSubscribe_doesNotMarkEpisodesAsPlayed() {
        let (podcast, episodes) = makePodcast(episodeCount: 10)

        podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: 3)

        for ep in episodes {
            XCTAssertFalse(ep.isPlayed,
                           "\(ep.guid) was hidden, not listened to — isPlayed must stay false")
        }
    }

    /// Guards the regression the fix must not cause: separating the axes must
    /// not stop the sweep from hiding anything.
    func test_autoHideOnSubscribe_stillHidesOlderEpisodes() {
        let (podcast, episodes) = makePodcast(episodeCount: 10)

        podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: 3)

        for i in 0..<3 {
            XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: episodes[i].guid),
                           "Episode \(i) is among the 3 newest — must stay visible")
        }
        for i in 3..<10 {
            XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episodes[i].guid),
                          "Episode \(i) is older than the keep window — must be hidden")
        }
        _ = podcast
    }

    /// A direct hide carries the same rule as the sweep. Drives the service
    /// directly rather than through `PodcastManager`, so no real-store
    /// `SyncStore` is stood up (see the note on `podcastManager`).
    func test_applyHiddenChanges_doesNotMarkEpisodesPlayed() {
        let (podcast, episodes) = makePodcast(episodeCount: 5)
        let svc = makeService(subscriptions: [podcast])

        svc.applyHiddenChanges(episodes.prefix(2).map { HiddenStateChange(guid: $0.guid, hidden: true) }, origin: .serverDelta)

        for ep in episodes.prefix(2) {
            XCTAssertTrue(svc.isHidden(guid: ep.guid))
            XCTAssertFalse(ep.isPlayed, "\(ep.guid) was hidden — isPlayed must stay false")
        }
    }

    /// EDGE: unhiding must not erase a genuine play. `setHidden` used to write
    /// `isPlayed = hidden` for anything previously hidden, so an episode the
    /// user really finished and then hid came back as unplayed.
    func test_unhide_preservesGenuinePlayedState() {
        let (podcast, episodes) = makePodcast(episodeCount: 3)
        let ep = episodes[0]
        ep.markPlayedIfNeeded()
        XCTAssertTrue(ep.isPlayed)

        let svc = makeService(subscriptions: [podcast])
        svc.setHidden(guid: ep.guid, hidden: true)
        svc.setHidden(guid: ep.guid, hidden: false)

        XCTAssertTrue(ep.isPlayed,
                      "The user genuinely played this episode before hiding it — unhiding must not clear that")
    }

    // MARK: - Visibility keys off hidden-ness, not the played flag

    /// With Hide Played off (the default) and Show Hidden off, a hidden episode
    /// must be out of the list on the strength of being hidden alone — not
    /// because something wrote isPlayed on it.
    func test_visibleEpisodes_excludesHidden_whenEpisodeIsNotPlayed() {
        let (_, episodes) = makePodcast(episodeCount: 5)
        let hidden: Set<String> = ["ep-3", "ep-4"]

        let visible = EpisodeVisibility.visible(
            episodes,
            hidePlayed: false,
            showHidden: false,
            isHidden: { hidden.contains($0.guid) }
        )

        XCTAssertEqual(visible.map(\.guid), ["ep-0", "ep-1", "ep-2"],
                       "Hidden episodes must be excluded even though none of them is played")
        _ = episodes
    }

    /// Show Hidden brings them back without needing a played flag to toggle.
    func test_visibleEpisodes_includesHidden_whenShowHiddenIsOn() {
        let (_, episodes) = makePodcast(episodeCount: 5)
        let hidden: Set<String> = ["ep-3", "ep-4"]

        let visible = EpisodeVisibility.visible(
            episodes,
            hidePlayed: false,
            showHidden: true,
            isHidden: { hidden.contains($0.guid) }
        )

        XCTAssertEqual(visible.count, 5)
    }

    /// The two axes are independent: Hide Played removes played episodes,
    /// Show Hidden governs hidden ones, and an episode caught by either rule
    /// stays out.
    func test_visibleEpisodes_treatsHiddenAndPlayedAsIndependentAxes() {
        let (_, episodes) = makePodcast(episodeCount: 4)
        episodes[0].markPlayedIfNeeded()          // played, not hidden
        let hidden: Set<String> = ["ep-1"]        // hidden, not played

        let visible = EpisodeVisibility.visible(
            episodes,
            hidePlayed: true,
            showHidden: false,
            isHidden: { hidden.contains($0.guid) }
        )

        XCTAssertEqual(visible.map(\.guid), ["ep-2", "ep-3"],
                       "ep-0 is filtered as played, ep-1 as hidden — each by its own rule")
    }

    /// The header count must report listening, not shelving — including on an
    /// install that upgraded with the bad state already on disk.
    ///
    /// Models a pre-repair library: the 7 hidden episodes still carry the
    /// `isPlayed = true` the old hide primitive wrote. The count must ignore
    /// them on the strength of their hidden-ness, so an un-repaired user stops
    /// seeing "8 played" for one episode they actually listened to.
    func test_playedCount_excludesHiddenEpisodes_onAPreRepairLibrary() {
        let (_, episodes) = makePodcast(episodeCount: 10)
        episodes[0].markPlayedIfNeeded()

        let hidden = Set(episodes.dropFirst(3).map(\.guid))
        for ep in episodes where hidden.contains(ep.guid) {
            ep.isPlayed = true   // the legacy conflation, as it exists on disk today
        }

        let count = EpisodeVisibility.playedCount(
            episodes,
            isHidden: { hidden.contains($0.guid) }
        )

        XCTAssertEqual(count, 1,
                       "Only ep-0 was actually played; the 7 hidden ones are shelved, not listened to")
    }
}

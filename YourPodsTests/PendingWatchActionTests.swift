import XCTest
import SwiftData
@testable import YourPods

/// A play on the Watch of an episode the Watch found in the feed itself. The phone keeps the
/// action until a refresh brings the episode in, then applies it through the normal paths.
@MainActor
final class PendingWatchActionTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var defaults: UserDefaults!
    private var eventTime: Date!
    private let suite = "PendingWatchActionTests"
    private let testProfileId = "test-profile-pending-watch"
    private let feedUrl = "https://example.com/feed"
    private var savedGuard: SuspensionGuard!

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        savedGuard = SuspensionGuard.shared
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        // Whole seconds a minute ago: recent enough never to expire, and exact as an action timestamp.
        eventTime = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 60)
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
        manager.pendingWatchActions = PendingWatchActionStore(defaults: defaults)
    }

    override func tearDown() async throws {
        SuspensionGuard.shared = savedGuard
        savedGuard = nil
        clearTestDefaults()
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "subscriptionUrls_\(testProfileId)",
            "lastSubscriptionSync_\(testProfileId)",
            "lastEpisodeActionSync_\(testProfileId)",
            "episodeActionMap",
            "syncConflictCounts",
            "serverProfiles",
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    @discardableResult
    private func subscribe(_ url: String) -> Podcast {
        let podcast = Podcast(url: url, title: "Pod")
        context.insert(podcast)
        try! context.save()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
        return podcast
    }

    private func pending(_ kind: PendingWatchAction.Kind, _ guid: String, feed: String? = nil,
                         position: Int? = nil) -> PendingWatchAction {
        PendingWatchAction(kind: kind, guid: guid, feedUrl: feed ?? feedUrl, position: position, eventTime: eventTime)
    }

    /// What a feed refresh leaves behind for one new episode.
    @discardableResult
    private func arrive(_ guid: String, in podcast: Podcast, durationSeconds: Int = 1800) -> Episode {
        let episode = Episode(guid: guid, title: "Ep", audioUrl: "https://example.com/\(guid).mp3",
                              durationSeconds: durationSeconds, podcast: podcast)
        context.insert(episode)
        try! context.save()
        return episode
    }

    /// Yields until the action map has an entry for `guid` (the mark-played push runs in a Task on
    /// this executor). No real-time sleep, so the class stays in the Smoke plan.
    private func awaitAction(for guid: String) async -> EpisodeAction? {
        for _ in 0..<500 {
            if let action = manager.getLatestAction(for: guid) { return action }
            await Task.yield()
        }
        return nil
    }

    // MARK: - Remember

    func test_rememberWatchAction_keepsActionsOnlyForSubscribedFeeds() {
        subscribe(feedUrl)

        XCTAssertTrue(manager.rememberWatchAction(pending(.markAsPlayed, "new-1")))
        XCTAssertFalse(manager.rememberWatchAction(pending(.markAsPlayed, "new-2", feed: "https://other.example.com/feed")),
                       "not a feed this profile subscribes to")

        XCTAssertEqual(manager.pendingWatchActions.entries(), [pending(.markAsPlayed, "new-1")])
    }

    // MARK: - Apply

    func test_applyPendingWatchActions_marksTheArrivedEpisodePlayed_atTheWatchsTime() async {
        let podcast = subscribe(feedUrl)
        manager.rememberWatchAction(pending(.markAsPlayed, "new-1"))
        let episode = arrive("new-1", in: podcast)

        manager.applyPendingWatchActions()

        XCTAssertTrue(episode.isPlayed)
        let action = await awaitAction(for: "new-1")
        XCTAssertEqual(action?.timestamp, Int(eventTime.timeIntervalSince1970), "stamped with when the Watch saw it")
        XCTAssertTrue(manager.pendingWatchActions.entries().isEmpty)
    }

    func test_applyPendingWatchActions_progressIsForwardOnly() {
        let podcast = subscribe(feedUrl)
        manager.rememberWatchAction(pending(.updateProgress, "ahead", position: 600))
        manager.rememberWatchAction(pending(.updateProgress, "behind", position: 100))
        manager.rememberWatchAction(pending(.updateProgress, "finished", position: 900))
        let ahead = arrive("ahead", in: podcast)
        let behind = arrive("behind", in: podcast)
        let finished = arrive("finished", in: podcast)
        behind.listenedSeconds = 300
        finished.isPlayed = true
        let finishedSeconds = finished.listenedSeconds

        manager.applyPendingWatchActions()

        XCTAssertEqual(ahead.listenedSeconds, 600)
        XCTAssertFalse(ahead.isPlayed)
        XCTAssertEqual(behind.listenedSeconds, 300, "a Watch position behind the iPhone's never rewinds it")
        XCTAssertEqual(finished.listenedSeconds, finishedSeconds, "no position for an episode already played")
        XCTAssertFalse(context.hasChanges, "the positions are saved")
        XCTAssertTrue(manager.pendingWatchActions.entries().isEmpty)
    }

    /// Guids are unique per podcast only.
    func test_applyPendingWatchActions_onlyTouchesTheEpisodeOfTheFeedTheWatchRead() {
        let podcast = subscribe(feedUrl)
        let other = subscribe("https://other.example.com/feed")
        manager.rememberWatchAction(pending(.markAsPlayed, "shared-guid"))
        let otherEpisode = arrive("shared-guid", in: other)

        manager.applyPendingWatchActions()

        XCTAssertFalse(otherEpisode.isPlayed, "same guid, different podcast")
        XCTAssertEqual(manager.pendingWatchActions.entries().count, 1, "still waiting for its own episode")

        let own = arrive("shared-guid", in: podcast)
        manager.applyPendingWatchActions()

        XCTAssertTrue(own.isPlayed)
        XCTAssertFalse(otherEpisode.isPlayed)
        XCTAssertTrue(manager.pendingWatchActions.entries().isEmpty)
    }

    func test_applyPendingWatchActions_doesNotMarkAnAlreadyPlayedEpisodeAgain() async {
        let podcast = subscribe(feedUrl)
        manager.rememberWatchAction(pending(.markAsPlayed, "played"))
        let episode = arrive("played", in: podcast)
        episode.isPlayed = true

        manager.applyPendingWatchActions()
        for _ in 0..<50 { await Task.yield() }

        XCTAssertEqual(episode.listenedSeconds, 0, "no second completion: it would set the position to the duration")
        XCTAssertNil(manager.getLatestAction(for: "played"), "no second completion is sent")
        XCTAssertTrue(manager.pendingWatchActions.entries().isEmpty)
    }

    /// A profile switch leaves the old profile's rows in the store: its kept actions wait and
    /// expire rather than mark a row this profile does not subscribe to.
    func test_applyPendingWatchActions_skipsAFeedNoLongerSubscribed() {
        let podcast = subscribe(feedUrl)
        manager.rememberWatchAction(pending(.markAsPlayed, "new-1"))
        let episode = arrive("new-1", in: podcast)
        manager.subscriptions.removeAll { $0.url == feedUrl }

        manager.applyPendingWatchActions()

        XCTAssertFalse(episode.isPlayed)
        XCTAssertEqual(manager.pendingWatchActions.entries().count, 1, "kept, to expire")
    }

    /// EDGE: A position exists nowhere but the kept entry: it goes only once a save has put it on disk.
    func test_applyPendingWatchActions_keepsAPositionWhoseSaveWasDeclined() {
        let podcast = subscribe(feedUrl)
        manager.rememberWatchAction(pending(.updateProgress, "new-1", position: 600))
        let episode = arrive("new-1", in: podcast)
        SuspensionGuard.shared = SuspensionGuard(acquire: { _ in nil })  // no background time: saves are skipped

        manager.applyPendingWatchActions()

        XCTAssertEqual(manager.pendingWatchActions.entries().count, 1, "kept until the position is on disk")

        SuspensionGuard.shared = savedGuard
        manager.applyPendingWatchActions()

        XCTAssertEqual(episode.listenedSeconds, 600)
        XCTAssertFalse(context.hasChanges, "the next run saved it")
        XCTAssertTrue(manager.pendingWatchActions.entries().isEmpty)
    }

    /// EDGE: Sync work stops when cancelled (hard rule): a cancelled run touches no episode and keeps
    /// every entry for the next refresh.
    func test_applyPendingWatchActions_aCancelledRunChangesNothing() async {
        let podcast = subscribe(feedUrl)
        manager.rememberWatchAction(pending(.markAsPlayed, "new-1"))
        manager.rememberWatchAction(pending(.updateProgress, "new-2", position: 600))
        let played = arrive("new-1", in: podcast)
        let positioned = arrive("new-2", in: podcast)
        let manager = self.manager!

        // Cancelled before it starts: the Task cannot run until this test suspends at the await.
        let run = Task { @MainActor in manager.applyPendingWatchActions() }
        run.cancel()
        await run.value

        XCTAssertFalse(played.isPlayed)
        XCTAssertEqual(positioned.listenedSeconds, 0)
        XCTAssertEqual(manager.pendingWatchActions.entries().count, 2, "kept for the next refresh")
    }
}

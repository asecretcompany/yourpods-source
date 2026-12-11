import XCTest
import SwiftData
@testable import YourPods

/// A failed hide/unhide/favorite push was never retried, and the next
/// `/playback/recent` delta could revert it — `hideEpisodes`/`unhideEpisodes`/
/// `toggleFavorite` applied local state immediately and pushed in a detached
/// `Task {}` with a log-only catch, with no outbox, dirty set, or pending queue
/// anywhere for this state, unlike `pendingSubscriptionRemovals` and the
/// completion outbox.
///
/// These tests are deliberately built against the TWO reachable revert shapes
/// the finding narrowed to (a hide on unplayed back-catalogue episodes creates
/// no server row on failure, so that specific scenario cannot revert):
///   - unhide-then-play: a failed/incomplete unhide push leaves the server
///     row `hidden=true`; the next delta must not re-apply that stale value
///     over the local unhide.
///   - star-then-play: identical shape on the `favorited` axis.
///
/// A spy that always echoes back whatever was pushed cannot fail either test —
/// `PendingPushSpyClient` below can fail on command, and the revert tests apply
/// a server value that deliberately CONFLICTS with the pending local push.
@MainActor
final class PendingHiddenFavoritePushTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var spy: PendingPushSpyClient!

    /// The active profile in every test but the recording-gate table: only a YourPods profile's sync drains pending
    /// pushes, so only it records them.
    private let profileId = "pending-push-test"

    override func setUp() async throws {
        try await super.setUp()
        clearDefaults()
        try makeManager(activeProfile: .yourpodsPro)
    }

    /// A fresh in-memory store and manager whose active profile is of `type` (`nil`: no profile), with the spy wired.
    private func makeManager(activeProfile type: ProfileType?, isVault: Bool = false, connectSpy: Bool = true) throws {
        if let type {
            let profile = ServerProfile(id: profileId, name: "Pending push test",
                                        baseUrl: isVault ? nil : "https://sync.example.com", username: "u",
                                        deviceId: "test-device", profileType: type)
            UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
            UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        }
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
        manager.settingsManager = SettingsManager.withTestAccounts()
        spy = PendingPushSpyClient()
        if connectSpy { manager.setSyncClient(spy, deviceId: "test-device") }
    }

    override func tearDown() async throws {
        clearDefaults()
        spy = nil
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearDefaults() {
        for key in [
            "hiddenEpisodeGuids", "favoriteEpisodeGuids", "episodeActionMap",
            "pendingHiddenPushes_global", "pendingFavoritePushes_global",
            "pendingHiddenPushes_\(profileId)", "pendingFavoritePushes_\(profileId)",
            "activeProfileId", "serverProfiles", "autoHideLog",
        ] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Fixture

    private func makeEpisode(guid: String = "ep-1", audioUrl: String = "https://cdn.example.com/ep1.mp3") -> Episode {
        let podcast = Podcast(url: "https://feeds.example.com/show.xml", title: "Show")
        context.insert(podcast)
        let episode = Episode(guid: guid, title: "Episode", audioUrl: audioUrl, podcast: podcast)
        context.insert(episode)
        manager.subscriptions = [podcast]
        XCTAssertNoThrow(try context.save())
        return episode
    }

    // MARK: - A failed push is recorded pending, not lost

    func test_failedUnhidePush_isRecordedPending_notLost() async throws {
        let episode = makeEpisode()
        await spy.setUnhideEpisodesShouldFail(true)

        let pushed = expectation(description: "unhide push attempted")
        // The spy fulfils one expectation from several protocol methods (`unhideEpisode`
        // singular and `unhideEpisodes` plural share `unhideExpectation`, as do the two
        // favourite methods), and a drain legitimately retries. Over-fulfilment is an
        // XCTest API violation that aborts the whole test with SIGABRT, so the count is
        // deliberately a floor, not an equality.
        pushed.assertForOverFulfill = false
        await spy.setUnhideExpectation(pushed)
        manager.unhideEpisodes([episode])
        await fulfillment(of: [pushed], timeout: 5)

        XCTAssertTrue(
            manager.episodeActionSync.pendingHiddenGuids().contains(episode.guid),
            "a failed push must be recorded pending, not silently dropped"
        )
    }

    func test_failedHidePush_isRecordedPending_notLost() async throws {
        let episode = makeEpisode()
        await spy.setHideEpisodesShouldFail(true)

        let pushed = expectation(description: "hide push attempted")
        pushed.assertForOverFulfill = false
        await spy.setHideExpectation(pushed)
        _ = await manager.hideEpisodes([episode]).value
        await fulfillment(of: [pushed], timeout: 5)

        XCTAssertTrue(
            manager.episodeActionSync.pendingHiddenGuids().contains(episode.guid),
            "a failed push must be recorded pending, not silently dropped"
        )
    }

    func test_failedFavoritePush_isRecordedPending_notLost() async throws {
        let episode = makeEpisode()
        await spy.setFavoriteEpisodesShouldFail(true)

        let pushed = expectation(description: "favorite push attempted")
        pushed.assertForOverFulfill = false
        await spy.setFavoriteExpectation(pushed)
        manager.toggleFavorite(episode: episode)
        await fulfillment(of: [pushed], timeout: 5)

        XCTAssertTrue(
            manager.episodeActionSync.pendingFavoriteGuids().contains(episode.guid),
            "a failed push must be recorded pending, not silently dropped"
        )
    }

    // MARK: - The drain step retries and clears on success

    func test_drain_retriesAndClears_aPendingUnhidePush() async throws {
        let episode = makeEpisode()
        await spy.setUnhideEpisodesShouldFail(true)
        let firstPush = expectation(description: "first (failing) unhide push")
        firstPush.assertForOverFulfill = false
        await spy.setUnhideExpectation(firstPush)
        manager.unhideEpisodes([episode])
        await fulfillment(of: [firstPush], timeout: 5)
        XCTAssertTrue(manager.episodeActionSync.pendingHiddenGuids().contains(episode.guid), "precondition")

        await spy.setUnhideEpisodesShouldFail(false)
        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        XCTAssertFalse(
            manager.episodeActionSync.pendingHiddenGuids().contains(episode.guid),
            "a successful drain must clear the pending push"
        )
        let batches = await spy.unhideBatchCalls
        XCTAssertEqual(batches.last, [episode.audioUrl!], "the drain must re-push exactly the failed episode")
    }

    /// Every other unhide records pending first; the auto-hide undo did not, so a hide the sweep had
    /// left pending was re-sent by the next drain and the episodes were hidden again on the server.
    func test_undoAutoHide_supersedesThePendingHide_withAPendingUnhide() async throws {
        let episode = makeEpisode()
        let feed = "https://feeds.example.com/show.xml"   // makeEpisode's show
        // What a sweep whose hide push failed leaves behind: the hide, its pending record, its log entry.
        manager.episodeActionSync.applyHiddenChanges([HiddenStateChange(guid: episode.guid, hidden: true)],
                                                     origin: .localUserAction)
        manager.episodeActionSync.recordPendingHiddenPush(guid: episode.guid, episodeUrl: episode.audioUrl ?? "",
                                                          podcastUrl: feed, hidden: true)
        let log = [feed: PodcastManager.AutoHideLogEntry(count: 1, guids: [episode.guid], lastUpdated: Date())]
        UserDefaults.standard.set(try JSONEncoder().encode(log), forKey: "autoHideLog")
        await spy.setUnhideEpisodesShouldFail(true)

        manager.undoAutoHide(forPodcastUrl: feed)

        XCTAssertEqual(manager.episodeActionSync.pendingHiddenPushes()[episode.guid]?.hidden, false,
                       "the undo replaces the stale pending hide, so the next drain un-hides instead of re-hiding")
    }

    func test_drain_retriesAndClears_aPendingFavoritePush() async throws {
        let episode = makeEpisode()
        await spy.setFavoriteEpisodesShouldFail(true)
        let firstPush = expectation(description: "first (failing) favorite push")
        firstPush.assertForOverFulfill = false
        await spy.setFavoriteExpectation(firstPush)
        manager.toggleFavorite(episode: episode)
        await fulfillment(of: [firstPush], timeout: 5)
        XCTAssertTrue(manager.episodeActionSync.pendingFavoriteGuids().contains(episode.guid), "precondition")

        await spy.setFavoriteEpisodesShouldFail(false)
        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        XCTAssertFalse(
            manager.episodeActionSync.pendingFavoriteGuids().contains(episode.guid),
            "a successful drain must clear the pending push"
        )
    }

    /// A locked account answers every request the same way, so the drain stops at the first refusal instead of going
    /// on to the favorites. Both stay pending for the next sync.
    func test_drain_stopsAtASystemicError_leavingTheRestPending() async throws {
        let episode = makeEpisode()
        await spy.setHideEpisodesShouldFail(true)
        await spy.setFavoriteEpisodesShouldFail(true)
        let hidePushed = expectation(description: "hide push attempted")
        hidePushed.assertForOverFulfill = false
        await spy.setHideExpectation(hidePushed)
        let favoritePushed = expectation(description: "favorite push attempted")
        favoritePushed.assertForOverFulfill = false
        await spy.setFavoriteExpectation(favoritePushed)
        _ = await manager.hideEpisodes([episode]).value
        manager.toggleFavorite(episode: episode)
        await fulfillment(of: [hidePushed, favoritePushed], timeout: 5)
        XCTAssertTrue(manager.episodeActionSync.pendingHiddenGuids().contains(episode.guid), "precondition")
        XCTAssertTrue(manager.episodeActionSync.pendingFavoriteGuids().contains(episode.guid), "precondition")
        let favoriteAttemptsBefore = await spy.favoriteBatchCalls.count

        await spy.setHideEpisodesShouldFail(false)
        await spy.setFavoriteEpisodesShouldFail(false)
        await spy.setHideEpisodesError(YourPodsProError.accountLocked)
        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        let favoriteAttemptsAfter = await spy.favoriteBatchCalls.count
        XCTAssertEqual(favoriteAttemptsAfter, favoriteAttemptsBefore, "no favorite request after the lock was met")
        XCTAssertTrue(manager.episodeActionSync.pendingHiddenGuids().contains(episode.guid))
        XCTAssertTrue(manager.episodeActionSync.pendingFavoriteGuids().contains(episode.guid))

        // And once the refusal clears, the next drain sends both.
        await spy.setHideEpisodesError(nil)
        await manager.drainPendingHiddenAndFavoritePushes(using: spy)
        XCTAssertFalse(manager.episodeActionSync.pendingHiddenGuids().contains(episode.guid))
        XCTAssertFalse(manager.episodeActionSync.pendingFavoriteGuids().contains(episode.guid))
    }

    // MARK: - The drain sends 200 a request and writes the map once

    /// The drain handed every pending hide (or unhide, or star) to one client call and cleared them only if all of it
    /// succeeded: one failed request resent every stored one next sync, and each re-hide brings its row back into
    /// every other device's next delta. A star request has no item cap, only the 1 MB body limit, answered as a 400.
    /// Now each request carries 200, the stored ones are cleared, the drain stops at the first failure, and the map is
    /// written once.
    func test_drain_sends200ARequest_clearsTheStoredOnes_andWritesTheMapOnce() async throws {
        enum Kind: CaseIterable { case hide, unhide, star }
        let sync: EpisodeActionSyncService = manager.episodeActionSync
        let show = "https://feeds.example.com/show.xml"
        let urls = (0..<450).map { (guid: "g\($0)", episodeUrl: "https://cdn.example.com/\($0).mp3") }
        for kind in Kind.allCases {
            let key = kind == .star ? "pendingFavoritePushes_\(profileId)" : "pendingHiddenPushes_\(profileId)"
            if kind == .star {
                sync.recordPendingFavoritePushes(urls.map {
                    (guid: $0.guid, episodeUrl: $0.episodeUrl, podcastUrl: show, favorited: true)
                })
            } else {
                sync.recordPendingHiddenPushes(urls.map {
                    (guid: $0.guid, episodeUrl: $0.episodeUrl, podcastUrl: show, hidden: kind == .hide)
                })
            }
            let spy = PendingPushSpyClient()
            await spy.setFailsFromBatch(2)
            let writes = DefaultsWriteCounter(key: key)

            await manager.drainPendingHiddenAndFavoritePushes(using: spy)
            writes.stop()

            let batches: [Int]
            switch kind {
            case .hide: batches = await spy.hideBatchCalls.map(\.count)
            case .unhide: batches = await spy.unhideBatchCalls.map(\.count)
            case .star: batches = await spy.favoriteBatchCalls.map(\.count)
            }
            let remaining = kind == .star ? sync.pendingFavoritePushes().count : sync.pendingHiddenPushes().count
            XCTAssertEqual(batches, [200, 200], "\(kind): the second request failed, and the drain sent no third")
            XCTAssertEqual(remaining, 250, "\(kind)")
            XCTAssertEqual(writes.count, 1, "\(kind)")
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// A Sync-tier account answers every star request with a 402, so the first one settles every star still to send.
    func test_drain_aStarRequestRefusedWith402_settlesTheRest_unsent() async throws {
        let sync: EpisodeActionSyncService = manager.episodeActionSync
        sync.recordPendingFavoritePushes((0..<450).map {
            (guid: "s\($0)", episodeUrl: "https://cdn.example.com/\($0).mp3",
             podcastUrl: "https://feeds.example.com/show.xml", favorited: true)
        })
        await spy.setFavoriteEpisodesError(YourPodsProError.subscriptionRequired(nil))

        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        let requests = await spy.favoriteBatchCalls.count
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(sync.pendingFavoritePushes().isEmpty)
    }

    /// The server can never store a star with a blank address and answers its request with a permanent 400, which
    /// would stop the drain ahead of every later request, every sync. It is cleared unsent.
    func test_drain_clearsABlankAddressedStar_unsent() async {
        let sync: EpisodeActionSyncService = manager.episodeActionSync
        sync.recordPendingFavoritePushes([
            (guid: "blank", episodeUrl: " \n", podcastUrl: "https://feeds.example.com/show.xml", favorited: true),
        ])

        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        let batches = await spy.favoriteBatchCalls
        XCTAssertTrue(batches.isEmpty)
        XCTAssertTrue(sync.pendingFavoritePushes().isEmpty)
    }

    // MARK: - A star carries its episode's metadata

    /// The star's first request, made when the user stars: the episode's title, its show's title, its artwork and its guid
    /// go with it, so the server can name the star after the episode leaves its feed.
    func test_toggleFavorite_pushesTheEpisodesMetadataWithTheStar() async throws {
        let episode = makeEpisode()
        episode.imageUrl = "https://cdn.example.com/art.jpg"
        let pushed = expectation(description: "favorite push")
        pushed.assertForOverFulfill = false
        await spy.setFavoriteExpectation(pushed)

        manager.toggleFavorite(episode: episode)
        await fulfillment(of: [pushed], timeout: 5)

        let batches = await spy.favoriteBatchCalls
        let sent = try XCTUnwrap(batches.first?.first, "no star request reached the client")
        XCTAssertEqual(sent.episodeUrl, "https://cdn.example.com/ep1.mp3")
        XCTAssertEqual(sent.podcastUrl, "https://feeds.example.com/show.xml")
        XCTAssertEqual(sent.title, "Episode")
        XCTAssertEqual(sent.podcastTitle, "Show")
        XCTAssertEqual(sent.artUrl, "https://cdn.example.com/art.jpg")
        XCTAssertEqual(sent.episodeGuid, "ep-1")
    }

    /// CarPlay's star builds its snapshot from the playing queue item. An item rebuilt from a server row with no title
    /// carries the placeholders (`WireString`), which are not the episode's names: the server would store them over the real
    /// ones, so they are left out, and the artwork and guid still go.
    func test_toggleFavoriteOfAQueueItem_leavesOutThePlaceholderTitles() async throws {
        let item = QueueItem(id: "rebuilt-guid", title: WireString.unknownEpisode, podcastTitle: WireString.unknownPodcast,
                             audioUrl: "https://cdn.example.com/rebuilt.mp3", artworkUrl: "https://cdn.example.com/art.jpg",
                             durationSeconds: 60, positionSeconds: 0, podcastUrl: "https://feeds.example.com/show.xml", pubDate: nil)
        let pushed = expectation(description: "favorite push")
        pushed.assertForOverFulfill = false
        await spy.setFavoriteExpectation(pushed)

        manager.toggleFavorite(queueItem: item)
        await fulfillment(of: [pushed], timeout: 5)

        let batches = await spy.favoriteBatchCalls
        let sent = try XCTUnwrap(batches.first?.first, "no star request reached the client")
        XCTAssertNil(sent.title, "the placeholder title is not the episode's name")
        XCTAssertNil(sent.podcastTitle, "the placeholder show is not the show's name")
        XCTAssertEqual(sent.artUrl, "https://cdn.example.com/art.jpg")
        XCTAssertEqual(sent.episodeGuid, "rebuilt-guid")
    }

    /// A star kept under the episode's audio URL (it arrived by sync with no guid) has no guid to send. The server writes the
    /// star's `episodeGuid` into the playback row's `episode_guid`, so the URL would replace the episode's real GUID. The
    /// titles and artwork still go.
    func test_toggleFavoriteOfAURLKeyedQueueItem_sendsNoGuid() async throws {
        let url = "https://cdn.example.com/url-keyed.mp3"
        let item = QueueItem(id: url, title: "Episode 42", podcastTitle: "Example Show",
                             audioUrl: url, artworkUrl: "https://cdn.example.com/art.jpg",
                             durationSeconds: 60, positionSeconds: 0, podcastUrl: "https://feeds.example.com/show.xml", pubDate: nil)
        let pushed = expectation(description: "favorite push")
        pushed.assertForOverFulfill = false
        await spy.setFavoriteExpectation(pushed)

        manager.toggleFavorite(queueItem: item)
        await fulfillment(of: [pushed], timeout: 5)

        let batches = await spy.favoriteBatchCalls
        let sent = try XCTUnwrap(batches.first?.first, "no star request reached the client")
        XCTAssertEqual(sent.title, "Episode 42")
        XCTAssertEqual(sent.podcastTitle, "Example Show")
        XCTAssertEqual(sent.artUrl, "https://cdn.example.com/art.jpg")
        XCTAssertNil(sent.episodeGuid, "the star's key is the audio URL, which is not a GUID")
    }

    // MARK: - The drain sends unstars 200 a request

    private static let unstarShow = "https://feeds.example.com/show.xml"

    /// Records `count` pending unstars, `u0` ... `u<count-1>`, and returns their addresses.
    @discardableResult
    private func recordPendingUnstars(_ count: Int) -> [String] {
        let urls = (0..<count).map { "https://cdn.example.com/u\($0).mp3" }
        manager.episodeActionSync.recordPendingFavoritePushes(urls.enumerated().map {
            (guid: "u\($0.offset)", episodeUrl: $0.element, podcastUrl: Self.unstarShow, favorited: false)
        })
        return urls
    }

    /// The drain unstarred one request per episode. Now each request carries up to 200, and every entry the server
    /// answered leaves the pending map.
    func test_drain_sendsPendingUnstarsInBatches() async throws {
        let urls = recordPendingUnstars(250)

        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        let batches = await spy.unfavoriteBatchCalls
        XCTAssertEqual(batches.map(\.count), [200, 50], "250 unstars are two requests, not 250")
        XCTAssertEqual(Set(batches.joined()), Set(urls))
        XCTAssertEqual(batches.joined().count, urls.count, "each address is sent once")
        XCTAssertTrue(manager.episodeActionSync.pendingFavoritePushes().isEmpty, "every entry is settled")
    }

    /// `/episodes/unfavorite` answers 400 for a whole body, so the refusal is no proof against any one entry. The batch
    /// goes again one entry at a time, as a refused completion batch does; the one entry that is refused on its own is
    /// settled only because its siblings landed.
    func test_drain_aRefusedUnstarBatch_isResentOneAtATime_andDropsOnlyTheEntryRefusedAlone() async throws {
        let urls = recordPendingUnstars(5)
        let poison = urls[2]
        await spy.setRefusedUnstarUrls([poison])

        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        let batches = await spy.unfavoriteBatchCalls
        XCTAssertEqual(batches.map(\.count), [5, 1, 1, 1, 1, 1], "the refused batch, then each entry alone")
        XCTAssertEqual(Set(batches.dropFirst().joined()), Set(urls), "each entry is resent exactly once")
        let accepted = await spy.acceptedUnstarUrls
        XCTAssertEqual(Set(accepted), Set(urls).subtracting([poison]), "the four siblings landed; the poisoned one did not")
        XCTAssertTrue(manager.episodeActionSync.pendingFavoritePushes().isEmpty,
                      "the siblings landed, so the entry refused alone is settled with them")
    }

    /// Every entry refused on its own is a server that refuses everything, not an entry to drop: after three refused
    /// with none landed the drain stops, and every entry stays pending.
    func test_drain_anUnstarBatchRefusedThroughout_settlesNothing() async throws {
        recordPendingUnstars(5)
        await spy.setUnfavoriteEpisodesError(YourPodsProError.httpError(400))

        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        let batches = await spy.unfavoriteBatchCalls
        XCTAssertEqual(batches.map(\.count), [5, 1, 1, 1], "the batch, then three refused alone with none landed: stop")
        XCTAssertEqual(manager.episodeActionSync.pendingFavoritePushes().count, 5, "nothing was proven against any entry")
    }

    /// A failure that is not a refusal of the body keeps the chunk and stops the drain: the next chunk would meet the
    /// same answer. A systemic one (a failing server) also ends the cycle.
    func test_drain_aServerErrorOnAnUnstarBatch_keepsItAndStops() async throws {
        let errors: [(name: String, error: Error)] = [
            ("a plain failure", NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "unstar failed"])),
            ("a 5xx", YourPodsProError.serverError(503)),
        ]
        for row in errors {
            clearDefaults()
            try makeManager(activeProfile: .yourpodsPro)
            recordPendingUnstars(450)
            await spy.setUnfavoriteEpisodesError(row.error)

            await manager.drainPendingHiddenAndFavoritePushes(using: spy)

            let batches = await spy.unfavoriteBatchCalls
            XCTAssertEqual(batches.map(\.count), [200], "\(row.name): the first request failed, and the drain sent no second")
            XCTAssertEqual(manager.episodeActionSync.pendingFavoritePushes().count, 450, "\(row.name): all kept for the next sync")
        }
    }

    /// Carry 28. The partial path of the unstar half: the first request lands and the second fails. What landed is settled,
    /// the failed request and the one after it stay pending, and no third request goes out.
    ///
    /// What the failure is decides what the cycle does next, and that is the other thing pinned here. A plain failure ends
    /// the unstar half only (`break`): the pending uncomplete behind it is still drained. A systemic one (a 5xx, an account
    /// lock, a 401, a 429) ends the whole cycle (`return false`), since the same answer awaits every request after it: the
    /// uncomplete is left pending for the next sync. Mutating `return false` to `break` fails the systemic row.
    func test_drain_aLaterUnstarRequestFailing_keepsItAndTheRest_andOnlyASystemicFailureEndsTheCycle() async throws {
        let rows: [(name: String, error: Error, uncompleteDrained: Bool)] = [
            ("a plain failure", NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "unstar failed"]), true),
            ("a 5xx", YourPodsProError.serverError(503), false),
            ("an account lock", YourPodsProError.accountLocked, false),
        ]
        for row in rows {
            clearDefaults()
            try makeManager(activeProfile: .yourpodsPro)
            let urls = recordPendingUnstars(450)
            let owed = EpisodeActionSyncService.PendingUncomplete(
                podcastUrl: Self.unstarShow, episodeUrl: "https://cdn.example.com/undone.mp3", stamp: Date(),
                restoredPosition: nil, restoredTotal: nil, restoredTimestamp: nil)
            UserDefaults.standard.set(try JSONEncoder().encode(["undone-guid": owed]), forKey: "pendingUncompletes_\(profileId)")
            defer { UserDefaults.standard.removeObject(forKey: "pendingUncompletes_\(profileId)") }
            XCTAssertEqual(manager.episodeActionSync.pendingUncompletes().count, 1, "\(row.name): precondition")
            await spy.setUnfavoriteError(row.error, fromBatch: 2)

            await manager.drainPendingHiddenAndFavoritePushes(using: spy)

            let batches = await spy.unfavoriteBatchCalls
            XCTAssertEqual(batches.map(\.count), [200, 200], "\(row.name): the second request failed, and the drain sent no third")
            let landed = Set(batches.first ?? [])
            let kept = manager.episodeActionSync.pendingFavoritePushes()
            XCTAssertEqual(Set(kept.values.map(\.episodeUrl)), Set(urls).subtracting(landed),
                           "\(row.name): the first request's 200 are settled; the failed request's 200 and the last 50 stay pending")
            XCTAssertEqual(kept.count, 250, row.name)
            XCTAssertEqual(manager.episodeActionSync.pendingUncompletes().isEmpty, row.uncompleteDrained,
                           "\(row.name): \(row.uncompleteDrained ? "a plain failure ends the unstar half only, so the uncomplete behind it is drained" : "a systemic failure ends the whole cycle, so the uncomplete stays pending")")
        }
    }

    /// A Sync-tier account answers every unstar request with a 402, so the first one settles every unstar still to
    /// send, as it does for stars.
    func test_drain_402_settlesTheRemainingUnstarsUnsent() async throws {
        recordPendingUnstars(450)
        await spy.setUnfavoriteEpisodesError(YourPodsProError.subscriptionRequired(nil))

        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        let batches = await spy.unfavoriteBatchCalls
        XCTAssertEqual(batches.map(\.count), [200])
        XCTAssertTrue(manager.episodeActionSync.pendingFavoritePushes().isEmpty)
    }

    /// The server skips only an empty address (`""`); a whitespace-only one is a no-op there. Either names no episode, so
    /// an address that is empty or only whitespace is settled unsent, and never travels in a batch with the others. The
    /// rows below use a whitespace-only one, the case the server does not skip.
    func test_drain_aBlankUnstarUrl_isSettledUnsent() async throws {
        let scenarios: [(name: String, urls: [String], sent: [[String]])] = [
            ("only a blank", [" \n"], []),
            ("a blank and a real one", [" \n", "https://cdn.example.com/real.mp3"], [["https://cdn.example.com/real.mp3"]]),
        ]
        for scenario in scenarios {
            clearDefaults()
            try makeManager(activeProfile: .yourpodsPro)
            manager.episodeActionSync.recordPendingFavoritePushes(scenario.urls.enumerated().map {
                (guid: "b\($0.offset)", episodeUrl: $0.element, podcastUrl: Self.unstarShow, favorited: false)
            })

            await manager.drainPendingHiddenAndFavoritePushes(using: spy)

            let batches = await spy.unfavoriteBatchCalls
            XCTAssertEqual(batches, scenario.sent, scenario.name)
            XCTAssertTrue(manager.episodeActionSync.pendingFavoritePushes().isEmpty, "\(scenario.name): settled")
        }
    }

    /// The favorites drain cleared each pushed star and unstar with its own decode and write of the whole map.
    func test_drain_clearsItsPushedStarsAndUnstars_inOneWrite() async throws {
        manager.episodeActionSync.recordPendingFavoritePushes((0..<8).map {
            (guid: "s\($0)", episodeUrl: "https://cdn.example.com/\($0).mp3",
             podcastUrl: "https://feeds.example.com/show.xml", favorited: $0 < 4)
        })
        let writes = DefaultsWriteCounter(key: "pendingFavoritePushes_\(profileId)")

        await manager.drainPendingHiddenAndFavoritePushes(using: spy)
        writes.stop()

        XCTAssertTrue(manager.episodeActionSync.pendingFavoritePushes().isEmpty)
        XCTAssertEqual(writes.count, 1, "4 stars and 4 unstars")
    }

    /// The drain clears what it sent, so an episode the user changes while a request is out keeps that change pending.
    func test_drain_keepsAChangeMadeWhileItsRequestWasOut_pending() async throws {
        let sync: EpisodeActionSyncService = manager.episodeActionSync
        let url = "https://cdn.example.com/g.mp3", show = "https://feeds.example.com/show.xml"
        sync.recordPendingHiddenPushes([(guid: "g", episodeUrl: url, podcastUrl: show, hidden: true)])
        await spy.setDuringHideBatch {
            sync.recordPendingHiddenPush(guid: "g", episodeUrl: url, podcastUrl: show, hidden: false)
        }

        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        XCTAssertEqual(sync.pendingHiddenPushes()["g"]?.hidden, false, "the user's unhide, still to send")
    }

    /// A drain with nothing pending must not touch the network at all.
    func test_drain_withNothingPending_pushesNothing() async {
        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        let hideBatches = await spy.unhideBatchCalls
        let favoriteBatches = await spy.favoriteBatchCalls
        XCTAssertTrue(hideBatches.isEmpty && favoriteBatches.isEmpty, "nothing pending must mean nothing pushed")
    }

    // MARK: - The reachable revert: a pending push survives a conflicting server echo

    /// unhide-then-play (the corrected flagship scenario): a failed/incomplete
    /// unhide push leaves the server row `hidden=true`. The very next delta
    /// echoes that stale value back — without the pending guard,
    /// `applyHiddenChanges` would re-hide the episode the user just unhid and is
    /// now playing.
    func test_pendingUnhidePush_survives_aConflictingServerEcho() async throws {
        let episode = makeEpisode()
        // Start hidden, matching the server's (stale) belief.
        manager.episodeActionSync.applyHiddenChanges([HiddenStateChange(guid: episode.guid, hidden: true)], origin: .serverDelta)
        XCTAssertTrue(manager.episodeActionSync.isHidden(guid: episode.guid), "precondition: starts hidden")

        await spy.setUnhideEpisodesShouldFail(true)
        let pushed = expectation(description: "unhide push attempted")
        pushed.assertForOverFulfill = false
        await spy.setUnhideExpectation(pushed)
        manager.unhideEpisodes([episode])
        await fulfillment(of: [pushed], timeout: 5)
        XCTAssertFalse(manager.episodeActionSync.isHidden(guid: episode.guid), "the local unhide must apply immediately, push notwithstanding")

        // The server's next delta window echoes the stale `hidden: true` this
        // push is trying to overwrite — CONFLICTING with the pending intent, not
        // just repeating it, so a spy that only ever echoes the client's own
        // value could not expose this.
        let stillApplied = manager.episodeActionSync.applyHiddenChanges([
            HiddenStateChange(guid: episode.guid, hidden: true)
        ], origin: .serverDelta)

        XCTAssertTrue(stillApplied, "an apply with nothing left to apply (all pending) must still report success")
        XCTAssertFalse(
            manager.episodeActionSync.isHidden(guid: episode.guid),
            "a server echo of the state the pending push is trying to overwrite must NOT revert it"
        )
    }

    /// The server keys a hidden row by `episodeUrl`, and a row a hide created carries no guid, so its change arrives keyed
    /// by the URL while the pending push is recorded under the episode's guid. The guard compared the two raw keys, and
    /// the stale echo slipped past it. A pending push is matched on the episode the row resolves to and on the URL the
    /// push sent. Once the push is confirmed and cleared, the re-served row applies: the server's cursor trails by its
    /// settle window, so the acknowledged row comes back on the next poll.
    func test_pendingHiddenPush_survives_aServerEchoKeyedAnotherWay_andTheRowAppliesOnceItClears() throws {
        let episode = makeEpisode()
        let audioUrl = try XCTUnwrap(episode.audioUrl)
        let sync = manager.episodeActionSync!
        let wire = "https://wire.example.com/other.mp3"
        // `pendingUrl` is the URL the push sent, which is the key the server stores the row under.
        let rows: [(name: String, echo: HiddenStateChange, pendingGuid: String, pendingUrl: String, readAs: String)] = [
            ("a guid-less row, keyed by its URL", HiddenStateChange(guid: audioUrl, hidden: true, episodeUrl: audioUrl),
             episode.guid, audioUrl, episode.guid),
            ("a row under another guid for the same wire URL, pending under a guid the library does not hold",
             HiddenStateChange(guid: "server-side-guid", hidden: true, episodeUrl: wire), "not-in-the-library", wire, "server-side-guid"),
            // Matched only through the episode the row resolves to: the push went out under another URL than the row's.
            ("a guid-less row at the library URL, the push sent under a different wire URL",
             HiddenStateChange(guid: audioUrl, hidden: true, episodeUrl: audioUrl), episode.guid, "https://wire.example.com/sent-as.mp3",
             episode.guid),
        ]
        for row in rows {
            _ = sync.applyHiddenChanges([HiddenStateChange(guid: row.readAs, hidden: false)], origin: .localUserAction)
            sync.recordPendingHiddenPush(guid: row.pendingGuid, episodeUrl: row.pendingUrl, podcastUrl: "https://feeds.example.com/show.xml", hidden: false)
            XCTAssertFalse(sync.isHidden(guid: row.readAs), "[\(row.name)] precondition: unhidden here, the unhide still owed")

            XCTAssertTrue(sync.applyHiddenChanges([row.echo], origin: .serverDelta), "[\(row.name)] nothing left to apply is a success")
            XCTAssertFalse(sync.isHidden(guid: row.readAs), "[\(row.name)] the stale echo must not revert the owed unhide")

            sync.clearPendingHiddenPush(guid: row.pendingGuid)
            XCTAssertTrue(sync.applyHiddenChanges([row.echo], origin: .serverDelta))
            XCTAssertTrue(sync.isHidden(guid: row.readAs), "[\(row.name)] once the push has cleared, the re-served row applies")
        }
    }

    /// star-then-play: identical shape on the `favorited` axis.
    func test_pendingFavoritePush_survives_aConflictingServerEcho() async throws {
        let episode = makeEpisode()
        manager.episodeActionSync.applyFavoriteChanges([FavoriteStateChange(guid: episode.guid, favorited: false)], origin: .serverDelta)
        XCTAssertFalse(manager.episodeActionSync.isFavorite(guid: episode.guid), "precondition: starts unstarred")

        await spy.setFavoriteEpisodesShouldFail(true)
        let pushed = expectation(description: "favorite push attempted")
        pushed.assertForOverFulfill = false
        await spy.setFavoriteExpectation(pushed)
        manager.toggleFavorite(episode: episode)
        await fulfillment(of: [pushed], timeout: 5)
        XCTAssertTrue(manager.episodeActionSync.isFavorite(guid: episode.guid), "the local star must apply immediately, push notwithstanding")

        // The server's next delta echoes the stale `favorited: false` — the
        // pre-star value this push is trying to overwrite.
        manager.episodeActionSync.applyFavoriteChanges([
            FavoriteStateChange(guid: episode.guid, favorited: false)
        ], origin: .serverDelta)

        XCTAssertTrue(
            manager.episodeActionSync.isFavorite(guid: episode.guid),
            "a server echo of the state the pending push is trying to overwrite must NOT revert it"
        )
    }

    // MARK: - autoHideOldEpisodes now actually pushes

    /// The doc comment on `autoHideOldEpisodes` claimed a server push that the
    /// code never made — every first-subscribe auto-hide silently never reached
    /// the server. This is a positive test of the fix, not the durability guard:
    /// it proves the push exists at all.
    func test_autoHideOldEpisodes_pushesToTheServer() async throws {
        let podcast = Podcast(url: "https://feeds.example.com/show.xml", title: "Show")
        context.insert(podcast)
        let episodes: [Episode] = (1...5).map { index in
            let ep = Episode(
                guid: "ep-\(index)",
                title: "Episode \(index)",
                audioUrl: "https://cdn.example.com/ep\(index).mp3",
                pubDate: Calendar.current.date(byAdding: .day, value: -index, to: Date()),
                podcast: podcast
            )
            context.insert(ep)
            return ep
        }
        podcast.episodes = episodes
        manager.subscriptions = [podcast]

        let pushed = expectation(description: "auto-hide push reached the client")
        pushed.assertForOverFulfill = false
        await spy.setHideExpectation(pushed)
        manager.autoHideOldEpisodes(for: podcast, keepRecent: 2)
        await fulfillment(of: [pushed], timeout: 5)

        let batches = await spy.hideBatchCalls
        XCTAssertFalse(batches.isEmpty, "autoHideOldEpisodes must push the episodes it hid to the server")
        XCTAssertEqual(batches.first?.count, 3, "must push exactly the episodes it hid, not the kept-recent ones")
    }

    // MARK: - A batch writes the pending map once per step

    /// 26.9 energy report: an OPML import spent its CPU decoding the pending-hide map, because the first-subscribe
    /// sweep recorded each episode with its own decode and re-encode of the whole map. 26.10.0 batched that
    /// record; the bulk hide and unhide, and the clear after each successful push, still went one episode at a time.
    func test_aBatch_recordsAndClearsItsPendingHides_inOneWriteEach() async throws {
        enum Action: String, CaseIterable { case hide, unhide, autoHide }
        for action in Action.allCases {
            UserDefaults.standard.removeObject(forKey: "pendingHiddenPushes_\(profileId)")
            let podcast = makeShow(named: action.rawValue, episodeCount: 5)
            let pushed = expectation(description: "\(action) push reached the client")
            pushed.assertForOverFulfill = false
            if action == .unhide { await spy.setUnhideExpectation(pushed) } else { await spy.setHideExpectation(pushed) }

            let writes = DefaultsWriteCounter(key: "pendingHiddenPushes_\(profileId)")
            switch action {
            case .hide: _ = await manager.hideEpisodes(podcast.episodes).value
            case .unhide: manager.unhideEpisodes(podcast.episodes)
            case .autoHide: manager.autoHideOldEpisodes(for: podcast, keepRecent: 2)
            }
            await fulfillment(of: [pushed], timeout: 5)
            let cleared = await pendingHidesCleared()
            writes.stop()

            XCTAssertTrue(cleared, "\(action): a successful push clears what it recorded")
            XCTAssertEqual(writes.count, 2, "\(action): one write records the batch and one clears it, not one per episode")
        }
    }

    // MARK: - Only a YourPods profile records pending pushes

    /// Only `ProSyncOrchestrator` drains pending hides and stars. Recorded on any other profile, nothing ever sent or
    /// cleared them: Vault has no client, and a paused gPodder profile never drains. The table measures local recording;
    /// the one undo that requires a YourPods client uses failing pushes to leave its outbox intact.
    func test_pendingHidesAndStars_areRecordedOnlyOnAYourPodsProfile() async throws {
        enum Action: String, CaseIterable { case toggleHidden, hide, unhide, autoHide, undoHide, toggleFavorite }
        let profiles: [(name: String, type: ProfileType?, isVault: Bool, records: Bool)] = [
            ("no profile", nil, false, false),
            ("Vault", .gpodder, true, false),
            ("gPodder", .gpodder, false, false),
            ("gpodder.net", .gpodderNet, false, false),
            ("YourPods", .yourpodsPro, false, true),
        ]
        for profile in profiles {
            for action in Action.allCases {
                clearDefaults()
                let connectedUndo = profile.records && action == .undoHide
                try makeManager(activeProfile: profile.type, isVault: profile.isVault, connectSpy: connectedUndo)
                if connectedUndo {
                    await spy.setHideEpisodesShouldFail(true)
                    await spy.setUnhideEpisodesShouldFail(true)
                }
                let podcast = makeShow(named: action.rawValue, episodeCount: 3)
                let episode = try XCTUnwrap(podcast.episodes.first)
                switch action {
                case .toggleHidden: _ = await manager.toggleHidden(episode: episode).value
                case .hide: _ = await manager.hideEpisodes(podcast.episodes).value
                case .unhide: manager.unhideEpisodes(podcast.episodes)
                case .autoHide: manager.autoHideOldEpisodes(for: podcast, keepRecent: 1)
                case .undoHide:
                    _ = await manager.hideEpisodes(podcast.episodes).value
                    let entry = try XCTUnwrap(manager.mostRecentBulkAction(for: podcast), "\(profile.name): undo entry")
                    UserDefaults.standard.removeObject(forKey: "pendingHiddenPushes_\(profileId)")
                    UserDefaults.standard.removeObject(forKey: "pendingHiddenPushes_global")
                    manager.undoBulkAction(entry)
                case .toggleFavorite: manager.toggleFavorite(episode: episode)
                }
                let recorded = manager.episodeActionSync.pendingHiddenPushes().count
                    + manager.episodeActionSync.pendingFavoritePushes().count
                XCTAssertEqual(recorded > 0, profile.records,
                               "\(profile.name), \(action): recorded \(recorded) pending push(es)")
            }
        }
    }

    // MARK: - Pending pushes nothing drains are removed

    /// Until recording became YourPods-only, every profile recorded pending hides and stars, and only a YourPods sync
    /// sent or cleared them. A 26.9 import could leave megabytes on a Vault device, loaded at every launch. Launch
    /// removes the maps of every saved profile but a YourPods one, and of the profile-less scope. A YourPods profile's
    /// map, paused or not, is what its next sync sends.
    func test_launchCleanup_removesThePendingMapsNothingDrains_andKeepsAYourPodsProfiles() throws {
        let suiteName = "PendingPushCleanup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profiles = [
            ServerProfile(id: "pro", name: "YourPods", baseUrl: "https://sync.example.com", username: "u",
                          deviceId: "d", profileType: .yourpodsPro),
            ServerProfile(id: "vault", name: "Vault Mode"),
            ServerProfile(id: "nextcloud", name: "Nextcloud", baseUrl: "https://cloud.example.com", username: "u",
                          deviceId: "d", profileType: .gpodder),
            ServerProfile(id: "gpodder-net", name: "gpodder.net", baseUrl: "https://gpodder.net", username: "u",
                          deviceId: "d", profileType: .gpodderNet),
        ]
        let scopes = profiles.map(\.id) + ["global"]
        for scope in scopes {
            defaults.set(Data("{}".utf8), forKey: "pendingHiddenPushes_\(scope)")
            defaults.set(Data("{}".utf8), forKey: "pendingFavoritePushes_\(scope)")
        }
        defaults.set(Data("[]".utf8), forKey: "pendingSubscriptionAdds_vault")

        EpisodeActionSyncService.removeUndrainedPendingPushes(savedProfiles: profiles, defaults: defaults)

        for scope in scopes {
            for key in ["pendingHiddenPushes_\(scope)", "pendingFavoritePushes_\(scope)"] {
                XCTAssertEqual(defaults.data(forKey: key) != nil, scope == "pro", "\(key)")
            }
        }
        XCTAssertNotNil(defaults.data(forKey: "pendingSubscriptionAdds_vault"), "only the pending push maps go")
    }

    /// A deleted profile's pending pushes go with it: nothing drains a profile that no longer exists, and one recreated
    /// with the same id would send them.
    func test_clearProfileData_removesThatProfilesPendingPushes() {
        manager.episodeActionSync.recordPendingHiddenPush(guid: "g", episodeUrl: "https://cdn.example.com/g.mp3",
                                                          podcastUrl: "https://feeds.example.com/s.xml", hidden: true)
        manager.episodeActionSync.recordPendingFavoritePush(guid: "g", episodeUrl: "https://cdn.example.com/g.mp3",
                                                            podcastUrl: "https://feeds.example.com/s.xml", favorited: true)
        XCTAssertNotNil(UserDefaults.standard.data(forKey: "pendingHiddenPushes_\(profileId)"), "precondition")
        XCTAssertNotNil(UserDefaults.standard.data(forKey: "pendingFavoritePushes_\(profileId)"), "precondition")

        manager.clearProfileData(profileId: profileId)

        XCTAssertNil(UserDefaults.standard.data(forKey: "pendingHiddenPushes_\(profileId)"))
        XCTAssertNil(UserDefaults.standard.data(forKey: "pendingFavoritePushes_\(profileId)"))
    }

    /// A show with `episodeCount` episodes a day apart, newest first, as the only subscription.
    private func makeShow(named name: String, episodeCount: Int) -> Podcast {
        let podcast = Podcast(url: "https://feeds.example.com/\(name).xml", title: name)
        context.insert(podcast)
        podcast.episodes = (1...episodeCount).map { index in
            let episode = Episode(guid: "\(name)-\(index)", title: "Episode \(index)",
                                  audioUrl: "https://cdn.example.com/\(name)/\(index).mp3",
                                  pubDate: Calendar.current.date(byAdding: .day, value: -index, to: Date()),
                                  podcast: podcast)
            context.insert(episode)
            return episode
        }
        manager.subscriptions = [podcast]
        XCTAssertNoThrow(try context.save())
        return podcast
    }

    /// Whether the push's fire-and-forget clear emptied the pending map within five seconds.
    private func pendingHidesCleared() async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while !manager.episodeActionSync.pendingHiddenPushes().isEmpty {
            guard Date() < deadline else { return false }
            await Task.yield()
        }
        return true
    }
}

/// Counts the writes to one `UserDefaults` key: KVO reports each `set` that changes it, on the writing thread.
/// Internal: `VaultPromotionTests` and `ImportLibraryTests` count pending-map writes with it too.
final class DefaultsWriteCounter: NSObject {
    private(set) var count = 0
    private let key: String

    init(key: String) {
        self.key = key
        super.init()
        UserDefaults.standard.addObserver(self, forKeyPath: key, options: [], context: nil)
    }

    func stop() { UserDefaults.standard.removeObserver(self, forKeyPath: key) }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        count += 1
    }
}

// MARK: - Spy

/// Records every hide/unhide/favorite/unfavorite call and can be told to fail
/// each independently — the "double that omits/truncates" this lane's tests
/// need: a spy that always succeeds is structurally incapable of exercising the
/// pending-push retry path, and one that always echoes the client's own value
/// cannot expose a REVERT (which requires a CONFLICTING server value).
private actor PendingPushSpyClient: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    var hideEpisodesShouldFail = false
    var unhideEpisodesShouldFail = false
    var favoriteEpisodesShouldFail = false
    /// When set, `hideEpisodes` throws it (a systemic failure such as the account being locked).
    var hideEpisodesError: Error?
    /// When set, the hide (and the unhide, and the star) batch call with this 1-based number, and every later one, fails.
    var failsFromBatch: Int?
    /// Runs during each hide batch call, as a change the user makes while the request is out.
    var duringHideBatch: (@MainActor @Sendable () -> Void)?
    /// When set, `favoriteEpisodes` throws it.
    var favoriteEpisodesError: Error?
    /// When set, `unfavoriteEpisodes` throws it.
    var unfavoriteEpisodesError: Error?
    /// Any `unfavoriteEpisodes` batch holding one of these answers 400, as the server refuses a body it cannot use.
    var refusedUnstarUrls: Set<String> = []
    /// When set, the `unfavoriteEpisodes` call with this 1-based number, and every later one, throws the error.
    var unfavoriteErrorFromBatch: (number: Int, error: Error)?

    private(set) var hideBatchCalls: [[ProHideEpisodeRequest]] = []
    private(set) var unhideBatchCalls: [[String]] = []
    private(set) var favoriteBatchCalls: [[ProFavoriteEpisodeRequest]] = []
    private(set) var unfavoriteBatchCalls: [[String]] = []
    /// The addresses of every unstar batch this spy answered with a 200.
    private(set) var acceptedUnstarUrls: [String] = []

    private var hideExpectation: XCTestExpectation?
    private var unhideExpectation: XCTestExpectation?
    private var favoriteExpectation: XCTestExpectation?

    func setHideExpectation(_ e: XCTestExpectation) { hideExpectation = e }
    func setUnhideExpectation(_ e: XCTestExpectation) { unhideExpectation = e }
    func setFavoriteExpectation(_ e: XCTestExpectation) { favoriteExpectation = e }

    func setHideEpisodesShouldFail(_ value: Bool) { hideEpisodesShouldFail = value }
    func setUnhideEpisodesShouldFail(_ value: Bool) { unhideEpisodesShouldFail = value }
    func setFavoriteEpisodesShouldFail(_ value: Bool) { favoriteEpisodesShouldFail = value }
    func setHideEpisodesError(_ error: Error?) { hideEpisodesError = error }
    func setFailsFromBatch(_ number: Int?) { failsFromBatch = number }
    func setDuringHideBatch(_ body: (@MainActor @Sendable () -> Void)?) { duringHideBatch = body }
    func setFavoriteEpisodesError(_ error: Error?) { favoriteEpisodesError = error }
    func setUnfavoriteEpisodesError(_ error: Error?) { unfavoriteEpisodesError = error }
    func setRefusedUnstarUrls(_ urls: Set<String>) { refusedUnstarUrls = urls }
    func setUnfavoriteError(_ error: Error, fromBatch number: Int) { unfavoriteErrorFromBatch = (number, error) }

    private func failIfDue(_ callNumber: Int) throws {
        guard let failsFromBatch, callNumber >= failsFromBatch else { return }
        throw NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "batch \(callNumber) failed"])
    }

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

    func hideEpisodes(_ episodes: [ProHideEpisodeRequest]) async throws {
        hideBatchCalls.append(episodes)
        defer { hideExpectation?.fulfill() }
        if let duringHideBatch { await duringHideBatch() }
        try failIfDue(hideBatchCalls.count)
        if let hideEpisodesError { throw hideEpisodesError }
        if hideEpisodesShouldFail {
            throw NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "hide failed"])
        }
    }

    func unhideEpisode(episodeUrl: String) async throws {
        unhideBatchCalls.append([episodeUrl])
        defer { unhideExpectation?.fulfill() }
        if unhideEpisodesShouldFail {
            throw NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "unhide failed"])
        }
    }

    func unhideEpisodes(_ episodeUrls: [String]) async throws {
        unhideBatchCalls.append(episodeUrls)
        defer { unhideExpectation?.fulfill() }
        try failIfDue(unhideBatchCalls.count)
        if unhideEpisodesShouldFail {
            throw NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "unhide failed"])
        }
    }

    func favoriteEpisodes(_ episodes: [ProFavoriteEpisodeRequest]) async throws {
        favoriteBatchCalls.append(episodes)
        defer { favoriteExpectation?.fulfill() }
        try failIfDue(favoriteBatchCalls.count)
        if let favoriteEpisodesError { throw favoriteEpisodesError }
        if favoriteEpisodesShouldFail {
            throw NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "favorite failed"])
        }
    }

    func unfavoriteEpisode(episodeUrl: String) async throws {
        defer { favoriteExpectation?.fulfill() }
        if favoriteEpisodesShouldFail {
            throw NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "unfavorite failed"])
        }
    }

    /// The batch the drain sends. Recorded here rather than left to the protocol's default, which would loop the
    /// singular call and hide the batch from every test.
    func unfavoriteEpisodes(_ episodeUrls: [String]) async throws {
        unfavoriteBatchCalls.append(episodeUrls)
        defer { favoriteExpectation?.fulfill() }
        try failIfDue(unfavoriteBatchCalls.count)
        if let unfavoriteEpisodesError { throw unfavoriteEpisodesError }
        if let unfavoriteErrorFromBatch, unfavoriteBatchCalls.count >= unfavoriteErrorFromBatch.number { throw unfavoriteErrorFromBatch.error }
        if !refusedUnstarUrls.isDisjoint(with: episodeUrls) { throw YourPodsProError.httpError(400) }
        if favoriteEpisodesShouldFail {
            throw NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "unfavorite failed"])
        }
        acceptedUnstarUrls.append(contentsOf: episodeUrls)
    }
}

import XCTest
import SwiftData
@testable import YourPods

@MainActor
final class PlayerManagerEpisodeDropTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcasts: PodcastManager!
    private var audio: AudioManager!
    private var player: PlayerManager!
    private var settings: SettingsManager!
    private var defaults: UserDefaults!
    private var suite: String!
    private var profile: String!
    private var savedDefaults: [String: Any] = [:]
    private var queueChanges = 0
    private var membershipChanges = 0
    private var current: QueueItem!
    private let feed = "https://drop.example.com/feed"
    private static let sharedKeys = ["activeProfileId", "savedQueue", "savedCurrentItem",
        "savedCurrentPosition", "savedPlaybackEventTime", "proQueueServerVerdict",
        "proQueueReadGated", "proSettingsReadGated", "proQueueSyncCompleted",
        "proQueueVersion", "hasCompletedInitialQueuePull", "episodeActionMap",
        FavoriteEpisodesPersistence.guidsKey, FavoriteEpisodesPersistence.snapshotsKey,
        PlayerManager.proQueueSyncServerGuidsKey, "pendingPlaylistPositions"]

    override func setUp() async throws {
        try await super.setUp()
        for key in Self.sharedKeys {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        profile = "episode-drop-\(UUID().uuidString)"
        UserDefaults.standard.set(profile, forKey: "activeProfileId")
        suite = "PlayerManagerEpisodeDropTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        settings = SettingsManager(defaults: defaults)
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        podcasts = PodcastManager(modelContext: context)
        podcasts.settingsManager = settings
        audio = AudioManager()
        try await audio.awaitQueueRestoration()
        // This fixture pins playback/queue changes, independently of system identity resolution.
        audio.feedCredentialPresenceResolver = { _ in .unknown }
        player = PlayerManager(audioManager: audio)
        player.podcastManager = podcasts
        player.settingsManager = settings
        podcasts.playerManager = player
        current = item("current", position: 123)
        audio.currentItem = current
        audio.replaceQueue([item("a"), item("b"), item("c")])
        audio.onQueueChanged = { [weak self] in self?.queueChanges += 1 }
        audio.onQueueMembershipChanged = { [weak self] in self?.membershipChanges += 1 }
    }

    override func tearDown() async throws {
        player.cancelInFlightPlaybackSync()
        await player.playbackSyncTask?.value
        audio.onQueueChanged = nil
        audio.onQueueMembershipChanged = nil
        podcasts.episodeActionSync.clearActionMapAndConflicts()
        podcasts.clearProfileData(profileId: profile)
        for url in [EpisodeActionSyncService.actionMapFileURL(forProfile: profile),
                    EpisodeActionSyncService.completionOutboxFileURL(forProfile: profile),
                    PlaybackBaselineStore.fileURL(forProfile: profile),
                    PlaybackBaselineStore.sharedStopsFileURL,
                    PlaybackBaselineStore.sharedDismissedFileURL] {
            try? FileManager.default.removeItem(at: url)
        }
        player = nil; audio = nil; podcasts = nil; settings = nil
        context = nil; container = nil
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        for key in Self.sharedKeys { UserDefaults.standard.removeObject(forKey: key) }
        for (key, value) in savedDefaults { UserDefaults.standard.set(value, forKey: key) }
        savedDefaults = [:]
        try await super.tearDown()
    }

    private func item(_ id: String, position: Int = 0, feedURL: String? = nil) -> QueueItem {
        QueueItem(id: id, title: id, podcastTitle: "Drop Show",
                  audioUrl: "https://drop.example.com/\(id).mp3", artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: position, podcastUrl: feedURL ?? feed, pubDate: nil)
    }

    @discardableResult
    private func episode(_ id: String, played: Bool = false, position: Int = 0) throws -> Episode {
        let podcast = podcasts.subscriptions.first ?? Podcast(url: feed, title: "Drop Show")
        if podcast.modelContext == nil {
            context.insert(podcast)
            podcasts.associateWithCurrentProfile(url: feed)
            podcasts.subscriptions = [podcast]
        }
        let episode = Episode(guid: id, title: id, audioUrl: "https://drop.example.com/\(id).mp3",
                              durationSeconds: 3600, podcast: podcast)
        episode.isPlayed = played
        episode.listenedSeconds = position
        context.insert(episode)
        try context.save()
        return episode
    }

    private func assertState(_ order: [String], changes: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(audio.queue.map(\.id), order, file: file, line: line)
        XCTAssertEqual(audio.currentItem, current, file: file, line: line)
        XCTAssertEqual(queueChanges, changes, file: file, line: line)
        XCTAssertEqual(membershipChanges, changes, file: file, line: line)
        XCTAssertNil(audio.testablePlayerItemUrl, file: file, line: line)
    }

    // Catches skipping insertion/bookkeeping or resetting a part-listened episode.
    func test_newLocalEpisode_insertsAndMarksInteractedWithoutResettingProgress() throws {
        let source = try episode("new", position: 217)
        XCTAssertTrue(player.acceptEpisodeDrop([.episode(source)], before: "b"))
        assertState(["a", "new", "b", "c"], changes: 1)
        XCTAssertEqual(audio.queue[1].positionSeconds, 217)
        XCTAssertFalse(source.isPlayed)
        XCTAssertEqual(source.listenedSeconds, 217)
        XCTAssertTrue(source.isInteracted)
    }

    // Catches re-running relisten bookkeeping on an already queued model.
    func test_queuedPlayedTwin_movesItsSavedSnapshotWithoutRelisten() async throws {
        let source = try episode("c", played: true, position: 3600)
        var twin = item("c", position: 222)
        twin.chaptersJSON = "[]"
        audio.onQueueChanged = nil; audio.onQueueMembershipChanged = nil
        audio.replaceQueue([item("a"), item("b"), twin])
        audio.onQueueChanged = { self.queueChanges += 1 }
        audio.onQueueMembershipChanged = { self.membershipChanges += 1 }
        let spy = EpisodeDropSyncSpy()
        player.setSyncClient(spy, deviceId: "drop-device")
        await player.playbackSyncTask?.value
        XCTAssertTrue(player.acceptEpisodeDrop([.episode(source)], before: "a"))
        assertState(["c", "a", "b"], changes: 1)
        XCTAssertEqual(audio.queue[0], twin)
        XCTAssertTrue(source.isPlayed)
        XCTAssertEqual(source.listenedSeconds, 3600)
        XCTAssertFalse(source.isInteracted)
        XCTAssertFalse(player.hasPendingRelistenWrite(episodeUrl: twin.audioUrl))
        let adds = await spy.adds
        let uncompletes = await spy.uncompletes
        XCTAssertTrue(adds.isEmpty)
        XCTAssertTrue(uncompletes.isEmpty)
    }

    // Catches partial writes before validating every source and stale placement.
    func test_rejectedBatch_keepsQueueAndPlayedStateWithoutRelisten() async throws {
        let valid = try episode("played", played: true, position: 3600)
        let invalid = try episode("invalid")
        invalid.audioUrl = nil
        let spy = EpisodeDropSyncSpy()
        player.setSyncClient(spy, deviceId: "drop-device")
        await player.playbackSyncTask?.value
        let cases: [([EpisodeDragSource], String?)] = [
            ([.episode(valid), .episode(invalid)], "b"),
            ([.episode(valid), .preview(item("current"))], "b"),
            ([.episode(valid)], "gone"),
            ([], nil),
            ([.preview(item("c"))], nil)
        ]
        for (sources, destination) in cases {
            XCTAssertFalse(player.acceptEpisodeDrop(sources, before: destination))
            assertState(["a", "b", "c"], changes: 0)
            XCTAssertTrue(valid.isPlayed)
            XCTAssertEqual(valid.listenedSeconds, 3600)
            XCTAssertFalse(valid.isInteracted)
            XCTAssertFalse(player.hasPendingRelistenWrite(episodeUrl: "https://drop.example.com/played.mp3"))
        }
        let adds = await spy.adds
        let uncompletes = await spy.uncompletes
        XCTAssertTrue(adds.isEmpty)
        XCTAssertTrue(uncompletes.isEmpty)
    }

    // Catches resolving a retained model after deletion/detachment or profile removal.
    func test_modelInvalidatedAfterRegistration_isRejectedBeforeReadingPersistedFields() throws {
        // Prepare every row before invalidation: creating another Podcast with the same
        // unique URL after clearing subscriptions would upsert/remap retained models.
        let deleted = try episode("deleted")
        let unsubscribed = try episode("unsubscribed")
        let podcastDeleted = try episode("podcast-deleted")
        let podcast = try XCTUnwrap(deleted.podcast)
        let detached = Episode(guid: "detached", title: "Detached", audioUrl: "https://drop.example.com/d.mp3")
        let cases: [(String, Episode, () -> Void)] = [
            ("deleted", deleted, { self.context.delete(deleted) }),
            ("detached", detached, {}),
            ("unsubscribed", unsubscribed, { self.podcasts.subscriptions = [] }),
            ("podcast-deleted", podcastDeleted, { self.context.delete(podcast) })
        ]
        for (kind, source, invalidate) in cases {
            podcasts.subscriptions = [podcast]
            let store = EpisodeDragStore()
            let token = store.register(.episode(source), profileID: profile)
            invalidate()
            let sources = try XCTUnwrap(store.consume([token], profileID: profile))
            XCTAssertFalse(player.acceptEpisodeDrop(sources, before: "b"), kind)
            assertState(["a", "b", "c"], changes: 0)
        }
    }

    // Catches ignored effective settings or losing downloaded-file lookup by GUID.
    func test_localAndMetadataSources_resolveGlobalAndPodcastSettingsAndDownloads() throws {
        settings.skipIntroSeconds = 11; settings.skipOutroSeconds = 19
        settings.playbackSpeed = 1.4; settings.p3Enabled = true
        let source = try episode("local")
        let podcast = try XCTUnwrap(source.podcast)
        podcast.effectiveSettings.skipIntroSeconds = 23
        podcast.effectiveSettings.playbackSpeed = 1.8
        podcast.effectiveSettings.privacyMode = false
        let downloads = DownloadManager()
        let localURL = URL(fileURLWithPath: "/episode-drop/local.mp3")
        let remoteURL = URL(fileURLWithPath: "/episode-drop/remote.mp3")
        let followedURL = URL(fileURLWithPath: "/episode-drop/followed.mp3")
        let favoriteURL = URL(fileURLWithPath: "/episode-drop/favorite.mp3")
        downloads.downloadedFiles = ["local": localURL, "remote": remoteURL,
                                     "followed": followedURL, "favorite": favoriteURL]
        player.downloadManager = downloads
        podcasts.episodeActionSync.setFavorite(guid: "favorite", favorited: true,
            snapshot: FavoriteEpisodeSnapshot(title: "Favorite", podcastUrl: feed,
                                             episodeUrl: "https://drop.example.com/favorite.mp3"))
        let remote = item("remote", feedURL: "https://unfollowed.example.com/feed")
        XCTAssertTrue(player.acceptEpisodeDrop([.episode(source), .preview(remote),
                                               .preview(item("followed")), .favorite(guid: "favorite")], before: nil))
        assertState(["a", "b", "c", "local", "remote", "followed", "favorite"], changes: 1)
        guard let local = audio.queue.first(where: { $0.id == "local" }),
              let preview = audio.queue.first(where: { $0.id == "remote" }) else { return XCTFail("drop missing") }
        XCTAssertEqual(local.skipIntroSeconds, 23); XCTAssertEqual(local.skipOutroSeconds, 19)
        XCTAssertEqual(local.playbackSpeed, 1.8); XCTAssertFalse(local.privacyMode)
        XCTAssertEqual(local.localFileUrl, localURL)
        XCTAssertEqual(preview.skipIntroSeconds, 11); XCTAssertEqual(preview.skipOutroSeconds, 19)
        XCTAssertEqual(preview.playbackSpeed, 1.4); XCTAssertTrue(preview.privacyMode)
        XCTAssertEqual(preview.localFileUrl, remoteURL)
        for (guid, url) in [("followed", followedURL), ("favorite", favoriteURL)] {
            let queued = try XCTUnwrap(audio.queue.first { $0.id == guid })
            XCTAssertEqual(queued.skipIntroSeconds, 23, guid)
            XCTAssertEqual(queued.skipOutroSeconds, 19, guid)
            XCTAssertEqual(queued.playbackSpeed, 1.8, guid)
            XCTAssertFalse(queued.privacyMode, guid)
            XCTAssertEqual(queued.localFileUrl, url, guid)
        }
    }

    // Catches a sheet-built item reaching playback or Up Next with the memberwise P3 default (audit 11.1).
    func test_preparedExternalItem_resolvesP3AndDownload_likeADroppedPreview() throws {
        settings.p3Enabled = true
        let downloads = DownloadManager()
        let remoteURL = URL(fileURLWithPath: "/episode-drop/remote.mp3")
        downloads.downloadedFiles = ["remote": remoteURL]
        player.downloadManager = downloads

        let unfollowed = player.preparedExternalItem(item("remote", feedURL: "https://unfollowed.example.com/feed"))
        XCTAssertTrue(unfollowed.privacyMode, "global P3 covers a show the listener does not follow")
        XCTAssertEqual(unfollowed.localFileUrl, remoteURL)

        // A followed show's own setting wins, as on the drag path.
        let row = try episode("followed-row")            // inserts and subscribes "Drop Show"
        let show = try XCTUnwrap(row.podcast)
        show.effectiveSettings.privacyMode = false
        XCTAssertFalse(player.preparedExternalItem(item("followed")).privacyMode)
    }

    // Catches UUID substitution, metadata loss, segment injection, or fabricated Episode rows.
    func test_previewFactory_preservesGUIDAndWholeEpisodeMetadataWithoutLocalEpisode() throws {
        let preview = PreviewEpisode(guid: "rss-guid", title: "Preview", pubDate: nil,
            description: "Description", audioUrl: "https://drop.example.com/rss.mp3", imageUrl: nil,
            durationSeconds: 900, chaptersUrl: "https://drop.example.com/chapters.json",
            transcriptUrl: "https://drop.example.com/transcript.vtt")
        let show = PodcastSearchResult(title: "Preview Show", feedUrl: feed, artworkUrl: nil,
            author: "Author", genre: nil, description: nil, websiteUrl: nil)
        let source = preview.makeQueueItem(audioUrl: "https://drop.example.com/rss.mp3", podcast: show)
        XCTAssertTrue(player.acceptEpisodeDrop([.preview(source)], before: "b"))
        assertState(["a", "rss-guid", "b", "c"], changes: 1)
        let queued = audio.queue[1]
        XCTAssertNotEqual(queued.id, preview.id.uuidString)
        XCTAssertEqual(queued.podcastUrl, feed)
        XCTAssertEqual(queued.chaptersUrl, "https://drop.example.com/chapters.json")
        XCTAssertEqual(queued.transcriptUrl, "https://drop.example.com/transcript.vtt")
        XCTAssertEqual(queued.episodeDescription, "Description")
        XCTAssertNil(queued.startSec); XCTAssertNil(queued.endSec)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Episode>()), 0)
    }

    // Catches sanitizing an invalid segment into a whole episode before placement rejects it.
    func test_mixedBatchWithOrdinaryGUIDPreviewSegment_isRejectedWithoutRelisten() async throws {
        let cases: [(String, Int?, Int?)] = [
            ("range", 10, 30), ("start-only", 10, nil), ("end-only", nil, 30)
        ]
        let episodes = try cases.map { try episode("new-played-\($0.0)", played: true, position: 3600) }
        let spy = EpisodeDropSyncSpy()
        player.setSyncClient(spy, deviceId: "drop-device")
        await player.playbackSyncTask?.value
        for (index, row) in cases.enumerated() {
            let (name, start, end) = row
            let source = episodes[index]
            var segment = item("ordinary-rss-guid-\(name)")
            segment.startSec = start
            segment.endSec = end
            XCTAssertFalse(player.acceptEpisodeDrop([.episode(source), .preview(segment)], before: "b"), name)
            assertState(["a", "b", "c"], changes: 0)
            XCTAssertTrue(source.isPlayed, name)
            XCTAssertEqual(source.listenedSeconds, 3600, name)
            XCTAssertFalse(source.isInteracted, name)
            XCTAssertFalse(player.hasPendingRelistenWrite(episodeUrl: "https://drop.example.com/new-played-\(name).mp3"), name)
        }
    }

    // Catches trusting the stale drag snapshot instead of the current star.
    func test_favoriteRereadsCurrentSnapshotAndUsesSettingsWithoutAnEpisode() throws {
        podcasts.episodeActionSync.setFavorite(guid: "star", favorited: true,
            snapshot: FavoriteEpisodeSnapshot(title: "Old", podcastUrl: feed,
                                             episodeUrl: "https://drop.example.com/old.mp3"))
        let store = EpisodeDragStore()
        let token = store.register(.favorite(guid: "star"), profileID: profile)
        podcasts.episodeActionSync.setFavorite(guid: "star", favorited: true,
            snapshot: FavoriteEpisodeSnapshot(title: "Fresh", podcastUrl: feed,
                                             episodeUrl: "https://drop.example.com/fresh.mp3"))
        settings.skipIntroSeconds = 17; settings.p3Enabled = true
        let sources = try XCTUnwrap(store.consume([token], profileID: profile))
        XCTAssertTrue(player.acceptEpisodeDrop(sources, before: "b"))
        assertState(["a", "star", "b", "c"], changes: 1)
        XCTAssertEqual(audio.queue[1].title, "Fresh")
        XCTAssertEqual(audio.queue[1].audioUrl, "https://drop.example.com/fresh.mp3")
        XCTAssertEqual(audio.queue[1].skipIntroSeconds, 17)
        XCTAssertTrue(audio.queue[1].privacyMode)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Episode>()), 0)
    }

    // Catches accepting incomplete/removed stars; old snapshot playback remains available.
    func test_removedAndIncompleteFavoriteSources_rejectTheWholeBatch() throws {
        let cases: [(String, FavoriteEpisodeSnapshot, Bool)] = [
            ("removed", .init(podcastUrl: feed, episodeUrl: "https://drop.example.com/star.mp3"), false),
            ("no-audio", .init(podcastUrl: feed), true),
            ("empty-audio", .init(podcastUrl: feed, episodeUrl: ""), true),
            ("no-feed", .init(episodeUrl: "https://drop.example.com/star.mp3"), true),
            ("empty-feed", .init(podcastUrl: "", episodeUrl: "https://drop.example.com/star.mp3"), true)
        ]
        for (guid, snapshot, keepStar) in cases {
            podcasts.episodeActionSync.setFavorite(guid: guid, favorited: true, snapshot: snapshot)
            let store = EpisodeDragStore()
            let token = store.register(.favorite(guid: guid), profileID: profile)
            if !keepStar { podcasts.episodeActionSync.setFavorite(guid: guid, favorited: false) }
            let sources = try XCTUnwrap(store.consume([token], profileID: profile))
            XCTAssertFalse(player.acceptEpisodeDrop([.preview(item("new"))] + sources, before: "b"), guid)
            assertState(["a", "b", "c"], changes: 0)
        }
        XCTAssertNotNil(FavoriteEpisodeSnapshot(episodeUrl: "https://drop.example.com/star.mp3").queueItem(id: "readable"))
    }

    // Catches choosing the wrong tier route, double-posting, or wrong placement flag.
    func test_newPlayedEpisode_usesExistingTierRelistenRouteOnlyAfterAcceptance() async throws {
        for (tier, destination, addToTop) in [("pro", "a", true), ("pro", "b", false), ("sync", "b", false), ("vault", "b", false)] {
            let guid = "\(tier)-\(destination)"
            let source = try episode(guid, played: true, position: 3600)
            let spy = EpisodeDropSyncSpy()
            if tier != "vault" {
                player.setSyncClient(spy, deviceId: "drop-device")
                await player.playbackSyncTask?.value
                player.recordQueueEntitlement(isPro: tier == "pro")
            } else {
                player.setSyncClient(nil, deviceId: "drop-device")
            }
            let called = XCTestExpectation(description: "accepted relisten")
            await spy.expectRelisten(called)
            XCTAssertTrue(player.acceptEpisodeDrop([.episode(source)], before: destination), tier)
            if tier != "vault" { await fulfillment(of: [called], timeout: 2) }
            XCTAssertFalse(source.isPlayed, tier)
            XCTAssertEqual(source.listenedSeconds, 0, tier)
            let adds = await spy.adds
            let uncompletes = await spy.uncompletes
            if tier == "pro" {
                XCTAssertEqual(adds.map(\.item.episodeGuid), [guid])
                XCTAssertEqual(adds.map(\.top), [addToTop])
                XCTAssertEqual(adds.first?.item.positionSec, 0)
                XCTAssertTrue(uncompletes.isEmpty)
            } else if tier == "sync" {
                XCTAssertEqual(uncompletes, [guid]); XCTAssertTrue(adds.isEmpty)
            } else {
                XCTAssertTrue(adds.isEmpty); XCTAssertTrue(uncompletes.isEmpty)
            }
            XCTAssertEqual(audio.currentItem, current)
            XCTAssertEqual(queueChanges, membershipChanges)
        }
        XCTAssertEqual(queueChanges, 4)
    }

    // Catches omitting the existing metadata enqueue relisten route after commit.
    func test_previewAndFavoriteRelistens_useExistingPlayedRowHelperAfterInsertion() async throws {
        let previewEpisode = try episode("preview-played", played: true, position: 3600)
        let favoriteEpisode = try episode("favorite-played", played: true, position: 3600)
        podcasts.episodeActionSync.setFavorite(guid: "favorite-played", favorited: true,
            snapshot: FavoriteEpisodeSnapshot(title: "Favorite", podcastUrl: feed,
                                             episodeUrl: "https://drop.example.com/favorite-played.mp3"))
        let spy = EpisodeDropSyncSpy(queue: false)
        podcasts.setSyncClient(spy, deviceId: "drop-device")
        await player.playbackSyncTask?.value
        let sources: [(String, EpisodeDragSource, Episode)] = [
            ("preview-played", .preview(item("preview-played")), previewEpisode),
            ("favorite-played", .favorite(guid: "favorite-played"), favoriteEpisode)
        ]
        for (index, row) in sources.enumerated() {
            let (guid, source, episode) = row
            let old = EpisodeAction(podcast: feed, episode: "https://drop.example.com/\(guid).mp3",
                guid: guid, action: "play", timestamp: Int(Date().timeIntervalSince1970),
                position: 3600, started: 0, total: 3600, device: "other")
            podcasts.episodeActionSync.replaceActionMap([guid: old])
            XCTAssertTrue(player.acceptEpisodeDrop([source], before: "b"), guid)
            XCTAssertFalse(episode.isPlayed, guid)
            XCTAssertEqual(episode.listenedSeconds, 0, guid)
            let marker = podcasts.episodeActionSync.newestPlayStateAction(guid: guid, audioUrl: old.episode)
            XCTAssertEqual(marker?.action, "play", guid)
            XCTAssertEqual(marker?.position, 0, guid)
            XCTAssertEqual(marker?.total, 0, guid)
            XCTAssertGreaterThan(marker?.timestamp ?? 0, old.timestamp, guid)
            _ = podcasts.applyEpisodeActionsWithStats(strategy: .serverWins)
            XCTAssertFalse(episode.isPlayed, guid)
            XCTAssertEqual(queueChanges, index + 1)
            XCTAssertEqual(membershipChanges, index + 1)
            XCTAssertEqual(audio.currentItem, current)
        }
        assertState(["a", "preview-played", "favorite-played", "b", "c"], changes: 2)
    }

    // A stored favorite or a preview has no Episode row, so nothing local says whether it finished. A
    // Pro server that finished it elsewhere hides it from Up Next as `completed` and reports it dropped,
    // so the episode the listener just queued vanishes. /queue/add is the relisten: the
    // server resets only a COMPLETED row, so it is safe to send blind.
    func test_episodeLessDropsOnPro_sendTheQueueAddRelisten() async throws {
        podcasts.episodeActionSync.setFavorite(guid: "fav-done", favorited: true,
            snapshot: FavoriteEpisodeSnapshot(title: "Favorite", podcastUrl: feed,
                                             episodeUrl: "https://drop.example.com/fav-done.mp3"))
        let spy = EpisodeDropSyncSpy()
        player.setSyncClient(spy, deviceId: "drop-device")
        await player.playbackSyncTask?.value
        player.recordQueueEntitlement(isPro: true)
        let rows: [(guid: String, source: EpisodeDragSource)] = [
            ("preview-done", .preview(item("preview-done"))),
            ("fav-done", .favorite(guid: "fav-done")),
        ]
        for row in rows {
            let called = XCTestExpectation(description: "relisten for \(row.guid)")
            await spy.expectRelisten(called)
            XCTAssertTrue(player.acceptEpisodeDrop([row.source], before: "b"), row.guid)
            await fulfillment(of: [called], timeout: 2)
        }
        let adds = await spy.adds
        let uncompletes = await spy.uncompletes
        XCTAssertEqual(adds.map(\.item.episodeGuid), ["preview-done", "fav-done"])
        XCTAssertTrue(uncompletes.isEmpty)
    }

    /// A search preview or shared link can name an episode the listener follows and has finished here. Queuing it is the
    /// same relisten `addToQueue` makes from the library: the local row is un-played (or the next pulled window's
    /// `pruneFinishedFromUpNext` takes it straight back out) and the server is told the finish is known.
    func test_externalEnqueueOfAFollowedPlayedEpisode_onPro_unplaysItLikeALibraryAdd() async throws {
        let followed = try episode("followed-done", played: true)
        let spy = EpisodeDropSyncSpy()
        player.setSyncClient(spy, deviceId: "drop-device")
        await player.playbackSyncTask?.value
        player.recordQueueEntitlement(isPro: true)

        let called = XCTestExpectation(description: "relisten for followed-done")
        await spy.expectRelisten(called)
        XCTAssertTrue(player.enqueueExternalItem(item("followed-done"), playNext: false))
        await fulfillment(of: [called], timeout: 2)

        XCTAssertFalse(followed.isPlayed, "the queued relisten is still played here, so the next prune drops it")
    }

    /// Every surface that queues an episode built outside the library goes through `enqueueExternalItem`, which prepares
    /// it, sends the relisten (gPodder marker, Pro `/queue/add`) and moves a queued twin on Play Next. A direct
    /// `insertNext`/`appendToQueue` skips all three (audit 11.11).
    func test_externalEnqueueSurfaces_queueThroughEnqueueExternalItem() throws {
        for file in ["Views/PodcastSearchView.swift", "Views/SharedEpisodePreviewSheet.swift",
                     "Views/Components/DownloadedRecordRow.swift", "Services/QueueAndDownload.swift"] {
            let source = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/\(file)"),
                                    encoding: .utf8)
            XCTAssertTrue(source.contains("enqueueExternalItem("), "\(file) does not queue through enqueueExternalItem")
            for direct in ["insertNext(", "appendToQueue("] {
                XCTAssertFalse(source.contains(direct), "\(file) queues with \(direct) directly")
            }
        }
    }

    // Audit 11.11: a preview or shared episode queued from its sheet is the same `.preview` item a drop
    // carries, so it sends the same relisten, and Play Next on an episode already in Up Next moves it.
    func test_externalEnqueueOnPro_sendsTheRelisten_andPlayNextMovesAQueuedTwin() async throws {
        let spy = EpisodeDropSyncSpy()
        player.setSyncClient(spy, deviceId: "drop-device")
        await player.playbackSyncTask?.value
        player.recordQueueEntitlement(isPro: true)

        let called = XCTestExpectation(description: "relisten for preview-done")
        await spy.expectRelisten(called)
        XCTAssertTrue(player.enqueueExternalItem(item("preview-done"), playNext: false))
        await fulfillment(of: [called], timeout: 2)
        let adds = await spy.adds
        XCTAssertEqual(adds.map(\.item.episodeGuid), ["preview-done"])

        XCTAssertTrue(player.enqueueExternalItem(item("c"), playNext: true), "c is already in Up Next")
        XCTAssertEqual(audio.queue.first?.id, "c", "Play Next moves the queued twin to the top")
    }

    // /playback/uncomplete zeroes the playhead unconditionally, so a Sync-tier account,
    // which cannot write the queue, sends it only for an episode it has evidence finished: the CAS
    // baseline last agreed with the server on completed. The unknown drop goes first and the barrier
    // is the second, FIFO from the main actor: once the second landed, a first would have too.
    func test_episodeLessDropsOnSyncTier_sendUncompleteOnlyForAKnownFinish() async throws {
        let spy = EpisodeDropSyncSpy()
        player.setSyncClient(spy, deviceId: "drop-device")
        await player.playbackSyncTask?.value
        player.recordQueueEntitlement(isPro: false)
        player.playbackBaselines.recordAgreement(episodeUrl: "https://drop.example.com/finished.mp3",
                                                 version: 4, completed: true)

        XCTAssertTrue(player.acceptEpisodeDrop([.preview(item("unknown"))], before: "b"))
        let called = XCTestExpectation(description: "relisten for the known finish")
        await spy.expectRelisten(called)
        XCTAssertTrue(player.acceptEpisodeDrop([.preview(item("finished"))], before: "b"))
        await fulfillment(of: [called], timeout: 2)

        let adds = await spy.adds
        let uncompletes = await spy.uncompletes
        XCTAssertEqual(uncompletes, ["finished"], "an unknown episode must not have its playhead zeroed")
        XCTAssertTrue(adds.isEmpty, "a Sync-tier account cannot write the queue")
    }

    // Catches losing gPodder's later marker, which would re-mark the episode played.
    func test_playedGPodderDrop_survivesLaterActionApplication() async throws {
        let source = try episode("gpodder", played: true, position: 3600)
        let spy = EpisodeDropSyncSpy(queue: false)
        podcasts.setSyncClient(spy, deviceId: "drop-device")
        await player.playbackSyncTask?.value
        let old = EpisodeAction(podcast: feed, episode: "https://drop.example.com/gpodder.mp3",
            guid: "gpodder", action: "play", timestamp: Int(Date().timeIntervalSince1970),
            position: 3600, started: 0, total: 3600, device: "other")
        podcasts.episodeActionSync.replaceActionMap(["gpodder": old])
        XCTAssertTrue(player.acceptEpisodeDrop([.episode(source)], before: "b"))
        assertState(["a", "gpodder", "b", "c"], changes: 1)
        let marker = podcasts.episodeActionSync.newestPlayStateAction(guid: "gpodder", audioUrl: old.episode)
        XCTAssertEqual(marker?.action, "play")
        XCTAssertEqual(marker?.position, 0); XCTAssertEqual(marker?.total, 0)
        XCTAssertGreaterThan(marker?.timestamp ?? 0, old.timestamp)
        _ = podcasts.applyEpisodeActionsWithStats(strategy: .serverWins)
        XCTAssertFalse(source.isPlayed)
        XCTAssertEqual(source.listenedSeconds, 0)
    }
}

/// Captures the existing SyncClient boundary, never replaces enqueue/local bookkeeping.
private actor EpisodeDropSyncSpy: SyncClient {
    struct Add: Sendable { let item: QueueSyncItem; let top: Bool }
    var adds: [Add] = []
    var uncompletes: [String] = []
    let supportsQueueSync: Bool
    var supportsSettingsSync: Bool { false }
    var supportsPlaybackReconciliation: Bool { false }
    private var relisten: XCTestExpectation?
    init(queue: Bool = true) { supportsQueueSync = queue }
    func expectRelisten(_ expectation: XCTestExpectation) { relisten = expectation }
    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
        adds.append(Add(item: item, top: addToTop)); relisten?.fulfill(); relisten = nil
        return nil
    }
    func uncompletePlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?, clientUpdatedAt: Date?) async throws {
        uncompletes.append(episodeGuid ?? episodeUrl); relisten?.fulfill(); relisten = nil
    }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { .init(items: items, droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta { .init(add: [], remove: [], timestamp: 0) }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

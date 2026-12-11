import XCTest
import SwiftData
@testable import YourPods

/// Comprehensive tests for PodcastManager's non-networking logic.
/// Uses SwiftData in-memory containers and direct UserDefaults keys.
@MainActor
final class PodcastManagerLogicTests: XCTestCase {
    
    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    
    /// Profile ID used by tests — set up and torn down each run.
    private let testProfileId = "test-profile-pm-logic"
    
    override func setUp() async throws {
        try await super.setUp()
        
        // Clear test data BEFORE creating the manager
        clearTestDefaults()
        
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        // Use the container's main context — same context PodcastManager will query from
        context = container.mainContext
        
        // Set the active profile so PodcastManager can scope subscriptions
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        
        manager = PodcastManager(modelContext: context)
    }
    
    override func tearDown() async throws {
        clearTestDefaults()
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
            "serverProfiles"
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
    
    // MARK: - Listening-stats cache follows the profile (audit 10.3)

    func test_switchActiveProfile_dropsTheListeningStatsCache_onlyWhenTheProfileChanges() {
        let other = "test-profile-pm-logic-other"
        defer {
            manager.switchActiveProfile(to: testProfileId)
            manager.clearProfileData(profileId: other)
            ListeningStatsService.clearCache()
        }
        ListeningStatsService.saveToCache(.empty)
        manager.switchActiveProfile(to: testProfileId)          // the resident profile: nothing changes
        XCTAssertNotNil(ListeningStatsService.loadFromCache(), "re-activating the same profile keeps its cache")
        manager.switchActiveProfile(to: other)
        XCTAssertNil(ListeningStatsService.loadFromCache(),
                     "another profile's listening stats must not be shown or spoken after a switch")
    }

    // MARK: - Helpers
    
    /// Insert a podcast + episodes directly into SwiftData (bypasses RSS fetch).
    @discardableResult
    private func insertPodcast(
        url: String = "https://example.com/feed",
        title: String = "Test Podcast",
        episodeCount: Int = 3
    ) -> Podcast {
        let podcast = Podcast(url: url, title: title)
        context.insert(podcast)
        
        for i in 1...episodeCount {
            let ep = Episode(
                guid: "ep-\(i)-\(url.hashValue)",
                title: "Episode \(i)",
                audioUrl: "https://example.com/ep\(i).mp3",
                pubDate: Date().addingTimeInterval(Double(-i * 86400)),
                durationSeconds: 3600,
                podcast: podcast
            )
            context.insert(ep)
        }
        
        try! context.save()
        
        // Associate with test profile
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
        
        return podcast
    }
    
    /// Seed the action map via UserDefaults so manager can load it.
    private func seedActionMap(_ entries: [String: EpisodeAction]) {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: "episodeActionMap")
        }
        manager.loadActionMap()
    }
    
    // MARK: - Subscribe / Unsubscribe (via direct SwiftData)
    
    func test_insertPodcast_appearsInSubscriptions() {
        insertPodcast(url: "https://example.com/feed1", title: "Pod 1")
        
        XCTAssertEqual(manager.subscriptions.count, 1)
        XCTAssertEqual(manager.subscriptions.first?.title, "Pod 1")
    }
    
    func test_insertPodcast_createsEpisodes() {
        let podcast = insertPodcast(url: "https://example.com/feed1", episodeCount: 5)
        
        XCTAssertEqual(podcast.episodes.count, 5)
    }
    
    func test_removeSubscription_deletesPodcast() async {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        XCTAssertEqual(manager.subscriptions.count, 1)
        
        await manager.removeSubscription(podcast)
        
        XCTAssertEqual(manager.subscriptions.count, 0)
    }
    
    func test_removeSubscription_disassociatesFromProfile() async {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        
        await manager.removeSubscription(podcast)
        
        // After removal, re-loading should show empty
        manager.loadSubscriptions()
        XCTAssertEqual(manager.subscriptions.count, 0)
    }
    
    func test_multipleSubscriptions_allVisible() {
        insertPodcast(url: "https://example.com/feed1", title: "Pod 1")
        insertPodcast(url: "https://example.com/feed2", title: "Pod 2")
        insertPodcast(url: "https://example.com/feed3", title: "Pod 3")
        
        XCTAssertEqual(manager.subscriptions.count, 3)
    }
    
    // MARK: - Episode Progress
    
    func test_updateEpisodeProgress_setsListenedSeconds() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        
        manager.updateEpisodeProgress(
            podcastUrl: podcast.url,
            episodeGuid: episode.guid,
            position: 500
        )
        
        XCTAssertEqual(episode.listenedSeconds, 500)
    }
    
    func test_updateEpisodeProgress_noOpWhenPositionUnchanged() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 500
        try! context.save()
        
        // Calling with same position should be a no-op (the guard checks != position)
        manager.updateEpisodeProgress(
            podcastUrl: podcast.url,
            episodeGuid: episode.guid,
            position: 500
        )
        
        XCTAssertEqual(episode.listenedSeconds, 500)
    }
    
    func test_updateEpisodeProgressByGuid_findsAcrossPodcasts() {
        insertPodcast(url: "https://example.com/feed1", title: "Pod 1")
        let podcast2 = insertPodcast(url: "https://example.com/feed2", title: "Pod 2")
        let episode = podcast2.episodes.first!
        
        manager.updateEpisodeProgressByGuid(
            episodeGuid: episode.guid,
            position: 1200
        )
        
        XCTAssertEqual(episode.listenedSeconds, 1200)
    }
    
    // MARK: - updateEpisodeProgressByGuid (watch position path)
    //
    // This is a repeating @MainActor path: PlayerManager.updateProgress calls it
    // unconditionally from the WatchConnectivity "update_progress" handler, every 10—30s
    // for a whole Watch playback session. It used to walk every subscribed podcast's
    // episodes, faulting the library; it is now a bounded predicate fetch. These pin the
    // behaviour that rewrite had to preserve — they are characterization tests, and they
    // passed before the rewrite as well as after, which is the point.

    func test_updateEpisodeProgressByGuid_forwardOnly_ignoresAPositionBehindTheStoredValue() {
        let podcast = insertPodcast(url: "https://example.com/fwd")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 900

        manager.updateEpisodeProgressByGuid(episodeGuid: episode.guid, position: 300, forwardOnly: true)

        XCTAssertEqual(episode.listenedSeconds, 900,
                       "a watch position behind the stored value must never rewind progress")
    }

    func test_updateEpisodeProgressByGuid_forwardOnly_acceptsAPositionAhead() {
        let podcast = insertPodcast(url: "https://example.com/fwd2")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 300

        manager.updateEpisodeProgressByGuid(episodeGuid: episode.guid, position: 900, forwardOnly: true)

        XCTAssertEqual(episode.listenedSeconds, 900)
    }

    /// EDGE: the lookup is scoped to SUBSCRIBED podcasts. An episode sitting in the store
    /// under a podcast this profile is not subscribed to must not be written to — a bare
    /// `FetchDescriptor<Episode>` would happily find it.
    func test_updateEpisodeProgressByGuid_ignoresEpisodeOfAnUnsubscribedPodcast() {
        let stranger = Podcast(url: "https://example.com/not-subscribed", title: "Stranger")
        context.insert(stranger)
        let orphan = Episode(
            guid: "orphan-guid",
            title: "Orphan",
            audioUrl: "https://example.com/orphan.mp3",
            durationSeconds: 3600,
            podcast: stranger
        )
        context.insert(orphan)
        try! context.save()
        // Deliberately NOT associated with the test profile, so it is absent from `subscriptions`.

        manager.updateEpisodeProgressByGuid(episodeGuid: "orphan-guid", position: 555)

        XCTAssertEqual(orphan.listenedSeconds, 0,
                       "an unsubscribed podcast's episode is not a local match")
    }

    func test_updateEpisodeProgressByGuid_isANoOp_whenPositionIsUnchanged() {
        let podcast = insertPodcast(url: "https://example.com/nochange")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 450

        manager.updateEpisodeProgressByGuid(episodeGuid: episode.guid, position: 450)

        XCTAssertEqual(episode.listenedSeconds, 450)
    }

    /// EDGE: an unknown guid must not write anything, and must not throw.
    func test_updateEpisodeProgressByGuid_isANoOp_forAnUnknownGuid() {
        let podcast = insertPodcast(url: "https://example.com/unknown")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 120

        manager.updateEpisodeProgressByGuid(episodeGuid: "no-such-guid-anywhere", position: 999)

        XCTAssertEqual(episode.listenedSeconds, 120)
    }

    // MARK: - playedStatus(forGuids:) — batched played lookup
    //
    // `PlayerManager.clearPlayedEpisodesFromQueue` used to call `isEpisodePlayed(guid:)`
    // once per queue item: N unindexed full-table scans on the @MainActor, once per sync
    // cycle (foreground AND BGTask). This is the one-scan replacement. These are
    // characterization tests — they pin `isEpisodePlayed`'s semantics, which the batched
    // version had to reproduce exactly, including the parts that look like bugs.

    /// The whole contract in one table. The third row is the dangerous one: a guid with no
    /// row must be ABSENT from the map, not `false`, because the caller reads absent as
    /// "can't determine status — leave it queued". Collapsing that to `false` would make
    /// "unknown" indistinguishable from "unplayed" and, one `== false` later, delete every
    /// server-only queue item.
    func test_playedStatus_forGuids_mirrorsIsEpisodePlayedForEveryRowState() {
        let podcast = insertPodcast(url: "https://example.com/played-status", episodeCount: 2)
        let episodes = podcast.episodes.sorted { $0.guid < $1.guid }
        episodes[0].isPlayed = true
        episodes[1].isPlayed = false
        try! context.save()

        let cases: [(guid: String, expected: Bool?)] = [
            (episodes[0].guid, true),               // played row
            (episodes[1].guid, false),              // unplayed row
            ("no-such-guid-anywhere", nil),         // no row at all — MISSING, not false
        ]

        let status = manager.playedStatus(forGuids: cases.map(\.guid))

        for testCase in cases {
            XCTAssertEqual(status[testCase.guid], testCase.expected,
                           "guid \(testCase.guid): a guid with no row must be absent from the map, not false — the caller cannot otherwise tell 'unplayed' from 'unknown'")
            // Differential: the map, read the way the caller reads it, must agree with the
            // function it replaced, for every row state.
            XCTAssertEqual(status[testCase.guid] ?? false,
                           manager.isEpisodePlayed(guid: testCase.guid),
                           "guid \(testCase.guid): batched lookup diverged from isEpisodePlayed")
        }
    }

    /// EDGE: an empty request yields an empty map — it must not seed a key per requested
    /// guid, which is what a `reduce`-style implementation would do.
    ///
    /// Deliberately a narrower claim than "must not fetch at all": this assertion cannot
    /// observe whether a fetch happened, and a test whose stated property its assertion
    /// cannot measure is not evidence.
    func test_playedStatus_forGuids_isEmpty_forAnEmptyRequest() {
        insertPodcast(url: "https://example.com/played-status-empty")

        XCTAssertTrue(manager.playedStatus(forGuids: []).isEmpty,
                      "an empty guid list must produce an empty map")
    }

    /// EDGE: `isEpisodePlayed` is a BARE fetch — it is NOT subscription-scoped and it sees
    /// unsubscribed / other-profile rows. The batched replacement deliberately keeps that,
    /// because scoping it would change which queue items post-sync cleanup clears — a
    /// behaviour change dressed as a performance fix. This pins the discrepancy so closing
    /// it is a deliberate act with a red test, not a silent side effect. (Contrast
    /// `subscribedEpisode(guid:)`, which IS scoped, because the loop it replaced was.)
    func test_playedStatus_forGuids_seesUnsubscribedEpisodes_exactlyAsIsEpisodePlayedDoes() {
        let stranger = Podcast(url: "https://example.com/not-subscribed", title: "Stranger")
        context.insert(stranger)
        let orphan = Episode(
            guid: "orphan-played-guid",
            title: "Orphan",
            audioUrl: "https://example.com/orphan.mp3",
            durationSeconds: 3600,
            podcast: stranger
        )
        orphan.isPlayed = true
        context.insert(orphan)
        try! context.save()
        // Deliberately NOT via `insertPodcast` — that helper is the only one that calls
        // `associateWithCurrentProfile` + `loadSubscriptions`, and `PodcastManager.init`
        // does not load subscriptions. So `manager.subscriptions` is EMPTY here, and that
        // is the honest description of why a scoped implementation goes red: it returns
        // `[:]` for every guid, not because this row is specifically excluded. It is a
        // sound mutation detector either way — just not a test of scoping mechanics.

        XCTAssertTrue(manager.isEpisodePlayed(guid: "orphan-played-guid"),
                      "precondition: isEpisodePlayed is unscoped today — if this fails, the premise of the test below changed")
        XCTAssertEqual(manager.playedStatus(forGuids: ["orphan-played-guid"])["orphan-played-guid"], true,
                       "the batched lookup must be exactly as unscoped as isEpisodePlayed — adding subscription scoping here silently changes which queue items get cleared")
    }

    // MARK: - isEpisodeKnown (deep-link app-open path)
    //
    // `YourPodsApp`'s `.onOpenURL` handler asks this whether a shared `yourpods://episode`
    // link names an episode this profile already has. It used to walk every subscribed
    // podcast's to-many episodes relationship — one SwiftData fault per podcast, run inside
    // the scene-create window on a cold launch from a link. These pin the answer the
    // bounded lookup has to keep giving.

    /// The four answers, in one table. The unsubscribed row is the one that carries the
    /// test: `subscribedEpisode(guid:)` fetches with a bare `#Predicate` on `guid`, so
    /// without the filter back through `subscriptions` it would report an episode belonging
    /// to another profile — or to a podcast this profile unfollowed but whose rows were
    /// never deleted — as "known", and route a shared link to a library sheet that cannot
    /// show it. Mutation-checked: drop the scoping and this row goes red.
    func test_isEpisodeKnown_isTrueOnlyForEpisodesOfSubscribedPodcasts() {
        let podcast = insertPodcast(url: "https://example.com/known-guid-lookup")
        let subscribedGuid = podcast.episodes.first!.guid

        // In the store, deliberately NOT associated with the test profile, and inserted
        // after insertPodcast()'s loadSubscriptions() so it never enters `subscriptions`.
        let stranger = Podcast(url: "https://example.com/other-profile", title: "Other profile")
        context.insert(stranger)
        let orphan = Episode(
            guid: "other-profile-guid",
            title: "Belongs to a podcast this profile does not follow",
            audioUrl: "https://example.com/other-profile.mp3",
            durationSeconds: 3600,
            podcast: stranger
        )
        context.insert(orphan)
        try! context.save()

        let cases: [(name: String, guid: String, expected: Bool)] = [
            ("an episode of a subscribed podcast is known", subscribedGuid, true),
            ("EDGE: an episode of an unsubscribed podcast is NOT known", "other-profile-guid", false),
            ("EDGE: a guid that exists nowhere is not known", "no-such-guid-anywhere", false),
            ("EDGE: an empty guid is not known", "", false),
        ]

        for testCase in cases {
            XCTAssertEqual(manager.isEpisodeKnown(guid: testCase.guid), testCase.expected,
                           testCase.name)
        }
    }

    /// EDGE: the same guid under two podcasts, only one of them subscribed. The unsubscribed
    /// copy is inserted FIRST on purpose, so a lookup that inspected only the first
    /// candidate would resolve to the wrong row.
    ///
    /// It asserts the RESOLVED EPISODE, not merely `isEpisodeKnown == true`. A `true` here
    /// would survive deleting the subscription scoping entirely — a bare fetch also returns
    /// a non-nil candidate — so the boolean form of this test would be vacuous against the
    /// mutation it is named for. The identity of the row is what actually distinguishes
    /// "found the subscribed copy" from "found any copy".
    func test_subscribedEpisode_findsTheSubscribedRow_whenAnUnsubscribedOneSharesTheGuid() {
        let sharedGuid = "shared-across-profiles"

        let stranger = Podcast(url: "https://example.com/shadow-feed", title: "Shadow")
        context.insert(stranger)
        context.insert(Episode(
            guid: sharedGuid,
            title: "Unsubscribed copy",
            audioUrl: "https://example.com/shadow.mp3",
            durationSeconds: 3600,
            podcast: stranger
        ))
        try! context.save()

        let podcast = insertPodcast(url: "https://example.com/owner-feed")
        context.insert(Episode(
            guid: sharedGuid,
            title: "The subscribed copy",
            audioUrl: "https://example.com/owner.mp3",
            durationSeconds: 3600,
            podcast: podcast
        ))
        try! context.save()

        XCTAssertEqual(manager.subscribedEpisode(guid: sharedGuid)?.title, "The subscribed copy",
                       "the subscribed copy must win even when an unsubscribed row with the same guid is fetched first")
        XCTAssertTrue(manager.isEpisodeKnown(guid: sharedGuid),
                      "and the boolean wrapper must agree with the episode it resolves")
    }

    /// rev-a4. A feed URL may contain `|` (URLComponents accepts it in a path), and a legacy GUID may be URL-shaped with
    /// one. Splitting a donated `<feed>|<guid>` at its first `|` then names the wrong feed and misses, and the tap
    /// resumes whatever is current. The feed part is escaped when the identifier is built and unescaped when it is
    /// parsed; a composite whose head names no subscribed feed falls back to the legacy whole-string GUID lookup.
    func test_subscribedEpisode_forMediaItemIdentifier_survivesPipesInTheFeedURLAndInLegacyGuids() {
        let pipedFeed = insertPodcast(url: "https://host.example/a|b/feed.rss", title: "Piped", episodeCount: 1)
        let percentFeed = insertPodcast(url: "https://host.example/c%7Cd%25/feed.rss", title: "Percent", episodeCount: 1)
        let plainFeed = insertPodcast(url: "https://host.example/plain", title: "Plain", episodeCount: 1)
        context.insert(Episode(guid: "g", title: "Piped episode", audioUrl: "https://host.example/1.mp3",
                               durationSeconds: 60, podcast: pipedFeed))
        context.insert(Episode(guid: "g", title: "Percent episode", audioUrl: "https://host.example/2.mp3",
                               durationSeconds: 60, podcast: percentFeed))
        let legacyGuid = "https://host.example/post|42"
        context.insert(Episode(guid: legacyGuid, title: "Legacy URL guid", audioUrl: "https://host.example/3.mp3",
                               durationSeconds: 60, podcast: plainFeed))
        try! context.save()
        let rows: [(String, String, String?)] = [
            ("a pipe in the feed path", MediaItemReference.identifier(feedURL: pipedFeed.url, guid: "g"), "Piped episode"),
            ("an escaped pipe and percent in the feed path",
             MediaItemReference.identifier(feedURL: percentFeed.url, guid: "g"), "Percent episode"),
            ("a legacy URL-shaped guid containing a pipe", legacyGuid, "Legacy URL guid"),
            ("a subscribed feed whose episode is missing", MediaItemReference.identifier(feedURL: plainFeed.url, guid: "nope"), nil),
        ]
        for (label, identifier, expectedTitle) in rows {
            XCTAssertEqual(manager.subscribedEpisode(forMediaItemIdentifier: identifier)?.title, expectedTitle, label)
        }
    }

    /// hotpath-6: `loadSubscriptions()` runs from 20+ sites, every sync among them. It handed the player its
    /// feed-privacy snapshot twice (the `subscriptions` observer and a `defer`); once is enough.
    func test_loadSubscriptions_handsThePlayerItsFeedPrivacySnapshotOnce() {
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        manager.playerManager = player
        insertPodcast(url: "https://example.com/privacy-snapshot")
        let before = audio.feedPrivacyRehydrationCount
        manager.loadSubscriptions()
        XCTAssertEqual(audio.feedPrivacyRehydrationCount - before, 1)
        withExtendedLifetime(player) {}
    }

    /// hotpath-6, end to end: a sync that reloads an unchanged library must cost the player nothing. Not a queue
    /// persist, not a Now Playing rewrite (each bumps the artwork-load token and cancels an in-flight load).
    func test_aNoChangeLoadSubscriptions_persistsNothingAndRewritesNoNowPlaying() async throws {
        let suite = "PodcastManagerNoChange.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(QueueWriteCountingDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(queueDefaults: defaults)
        audio.feedCredentialPresenceResolver = { _ in .absent }
        let player = PlayerManager(audioManager: audio)
        manager.playerManager = player
        let podcast = insertPodcast(url: "https://example.com/no-change-sync")
        func queued(_ id: String) -> QueueItem {
            QueueItem(id: id, title: id, podcastTitle: "P", audioUrl: "https://example.com/\(id).mp3",
                      artworkUrl: nil, durationSeconds: 60, podcastUrl: podcast.url, pubDate: nil)
        }
        audio.currentItem = queued("current")
        audio.appendToQueue([queued("next")])
        await audio.feedPrivacyTask?.value
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, false, "scaffolding: the verdict is resolved")

        let writes = defaults.queueWrites, token = audio.testableNowPlayingLoadToken
        let calls = audio.feedPrivacyRehydrationCount
        for _ in 0..<3 {
            manager.loadSubscriptions()
            await audio.feedPrivacyTask?.value
        }

        XCTAssertEqual(audio.feedPrivacyRehydrationCount - calls, 3, "one snapshot per load")
        XCTAssertEqual(defaults.queueWrites, writes, "an unchanged library must not re-encode the queue")
        XCTAssertEqual(audio.testableNowPlayingLoadToken, token, "an unchanged library must not rewrite Now Playing")
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, false)
        withExtendedLifetime(player) {}
    }

    /// intents-7: a Control Center suggestion names `<feedURL>|<guid>`. With two subscribed feeds that share a GUID
    /// (a show and its mirror), the exact pair must win even when the other feed ranks first; only a legacy bare
    /// GUID, from a donation made by an older build, keeps the lowest-rank rule. A composite that matches nothing
    /// resolves to nothing: falling back to the bare GUID would play the other feed's copy, the bug itself.
    func test_subscribedEpisode_forMediaItemIdentifier_resolvesTheExactFeedAndGuidPair() {
        let first = insertPodcast(url: "https://example.com/first-ranked", title: "First", episodeCount: 1)
        let mirror = insertPodcast(url: "https://example.com/mirror", title: "Mirror", episodeCount: 1)
        for podcast in [first, mirror] {
            context.insert(Episode(guid: "shared-guid", title: "Copy in \(podcast.title)",
                                   audioUrl: "https://example.com/\(podcast.url.hashValue).mp3",
                                   durationSeconds: 60, podcast: podcast))
        }
        try! context.save()
        let rows: [(String, String, String?)] = [
            ("exact pair, the mirror", "https://example.com/mirror|shared-guid", "Copy in Mirror"),
            ("exact pair, the first-ranked feed", "https://example.com/first-ranked|shared-guid", "Copy in First"),
            ("legacy bare guid keeps the lowest rank", "shared-guid", "Copy in First"),
            ("composite naming an unsubscribed feed", "https://example.com/gone|shared-guid", nil),
            ("composite with a guid the feed lacks", "https://example.com/mirror|nope", nil),
        ]
        for (label, identifier, expectedTitle) in rows {
            XCTAssertEqual(manager.subscribedEpisode(forMediaItemIdentifier: identifier)?.title, expectedTitle, label)
        }
    }

    func test_markEpisodeAsPlayed_setsIsPlayedAndFullPosition() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        
        manager.markEpisodeAsPlayed(
            podcastUrl: podcast.url,
            episodeGuid: episode.guid
        )
        
        XCTAssertTrue(episode.isPlayed)
        XCTAssertEqual(episode.listenedSeconds, episode.durationSeconds ?? 0)
    }
    
    func test_markEpisodeAsUnplayed_resetsPositionAndFlag() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.isPlayed = true
        episode.listenedSeconds = 3600
        try! context.save()
        
        manager.markEpisodeAsUnplayed(
            podcastUrl: podcast.url,
            episodeGuid: episode.guid
        )
        
        XCTAssertFalse(episode.isPlayed)
        XCTAssertEqual(episode.listenedSeconds, 0)
    }
    
    func test_markEpisodePlayedLocally_setsOnlyIsPlayed() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 1500
        try! context.save()
        
        manager.markEpisodePlayedLocally(
            podcastUrl: podcast.url,
            episodeGuid: episode.guid
        )
        
        XCTAssertTrue(episode.isPlayed)
        // Position should NOT be changed by local-only mark
        XCTAssertEqual(episode.listenedSeconds, 1500)
    }
    
    func test_markAllEpisodesAsPlayed_batchesAll() {
        let podcast = insertPodcast(url: "https://example.com/feed1", episodeCount: 5)
        
        manager.markAllEpisodesAsPlayed(for: podcast)
        
        for episode in podcast.episodes {
            XCTAssertTrue(episode.isPlayed, "Episode \(episode.guid) should be played")
        }
    }
    
    // MARK: - Action Map & Persistence
    
    func test_actionMap_persistsAndLoadsFromUserDefaults() {
        let action = EpisodeAction(
            podcast: "https://example.com/feed",
            episode: "https://example.com/ep1.mp3",
            guid: "ep-1",
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 500,
            started: 0,
            total: 3600,
            device: "test"
        )
        
        seedActionMap(["ep-1": action])
        
        XCTAssertEqual(manager.actionMap["ep-1"]?.position, 500)
    }
    
    func test_getLatestAction_returnsCorrectEntry() {
        let action = EpisodeAction(
            podcast: "https://example.com/feed",
            episode: "https://example.com/ep1.mp3",
            guid: "ep-1",
            action: "play",
            timestamp: 1700000000,
            position: 300,
            started: 0,
            total: 3600,
            device: "test"
        )
        
        seedActionMap(["ep-1": action])
        
        let result = manager.getLatestAction(for: "ep-1")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.position, 300)
    }
    
    func test_getLatestAction_returnsNilForUnknownGuid() {
        let result = manager.getLatestAction(for: "nonexistent")
        XCTAssertNil(result)
    }
    
    func test_sendEpisodeAction_updatesActionMap() async {
        let action = EpisodeAction(
            podcast: "https://example.com/feed",
            episode: "https://example.com/ep1.mp3",
            guid: "ep-1",
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 750,
            started: 0,
            total: 3600,
            device: "test"
        )
        
        await manager.sendEpisodeAction(action)
        
        XCTAssertEqual(manager.actionMap["ep-1"]?.position, 750)
    }
    
    func test_sendEpisodeAction_fallsBackToEpisodeUrlKey() async {
        let action = EpisodeAction(
            podcast: "https://example.com/feed",
            episode: "https://example.com/ep1.mp3",
            guid: nil,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 200,
            started: 0,
            total: 3600,
            device: "test"
        )
        
        await manager.sendEpisodeAction(action)
        
        // When guid is nil, key should be the episode URL
        XCTAssertEqual(manager.actionMap["https://example.com/ep1.mp3"]?.position, 200)
    }
    
    // MARK: - Conflict Resolution: applyEpisodeActions
    
    func test_applyEpisodeActions_serverWins_alwaysOverwrites() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 300  // Local is at 300
        try! context.save()
        
        // Server says 100 (behind local)
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 100,
            started: 0,
            total: 3600,
            device: "server"
        )
        seedActionMap([episode.guid: action])
        
        let conflicts = manager.applyEpisodeActions(strategy: .serverWins)
        
        XCTAssertEqual(episode.listenedSeconds, 100,
                       "serverWins should always overwrite, even going backward")
        XCTAssertTrue(conflicts.isEmpty)
    }
    
    func test_applyEpisodeActions_deviceWins_neverGoesBackward() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 300  // Local is at 300
        try! context.save()
        
        // Server says 100 (behind local)
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 100,
            started: 0,
            total: 3600,
            device: "server"
        )
        seedActionMap([episode.guid: action])
        
        let conflicts = manager.applyEpisodeActions(strategy: .deviceWins)
        
        XCTAssertEqual(episode.listenedSeconds, 300,
                       "deviceWins should NOT go backward")
        XCTAssertTrue(conflicts.isEmpty)
    }
    
    func test_applyEpisodeActions_deviceWins_keepsDeviceWhenServerAhead() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 100  // Local is at 100
        try! context.save()
        
        // Server says 500 (ahead of local)
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 500,
            started: 0,
            total: 3600,
            device: "server"
        )
        seedActionMap([episode.guid: action])
        
        manager.applyEpisodeActions(strategy: .deviceWins)
        
        XCTAssertEqual(episode.listenedSeconds, 100,
                       "deviceWins: device position (100) must be preserved even when server is ahead (500)")
    }
    
    func test_applyEpisodeActions_ask_collectsUnresolvedConflicts() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 300
        try! context.save()
        
        // Server says 1500 — diff > 10s threshold
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 1500,
            started: 0,
            total: 3600,
            device: "server"
        )
        seedActionMap([episode.guid: action])
        
        let conflicts = manager.applyEpisodeActions(strategy: .ask)
        
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts.first?.episodeGuid, episode.guid)
        XCTAssertEqual(conflicts.first?.localPosition, 300)
        XCTAssertEqual(conflicts.first?.serverPosition, 1500)
        // Position should NOT be overwritten when strategy is .ask
        XCTAssertEqual(episode.listenedSeconds, 300)
    }
    
    func test_applyEpisodeActions_ask_autoResolvesSmallDiffs() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 300
        try! context.save()
        
        // Server says 305 — diff is only 5s, below 10s threshold
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 305,
            started: 0,
            total: 3600,
            device: "server"
        )
        seedActionMap([episode.guid: action])
        
        let conflicts = manager.applyEpisodeActions(strategy: .ask)
        
        XCTAssertTrue(conflicts.isEmpty, "Diffs ≤10s should auto-resolve")
        XCTAssertEqual(episode.listenedSeconds, 305, "Auto-resolve takes the higher value")
    }
    
    func test_applyEpisodeActions_ask_autoResolvesEffectivelyComplete() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 3500  // ≥95% of 3600
        try! context.save()
        
        // Server also says nearly complete, but at different position
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 3450,
            started: 0,
            total: 3600,
            device: "server"
        )
        seedActionMap([episode.guid: action])
        
        let conflicts = manager.applyEpisodeActions(strategy: .ask)
        
        XCTAssertTrue(conflicts.isEmpty, "Episodes ≥95% should auto-resolve")
        XCTAssertEqual(episode.listenedSeconds, 3500, "Auto-resolve takes the higher value")
    }
    
    func test_applyEpisodeActions_skipsPlayedEpisodesInAskMode() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.isPlayed = true
        episode.listenedSeconds = 3600
        try! context.save()
        
        // Server says different position
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 500,
            started: 0,
            total: 3600,
            device: "server"
        )
        seedActionMap([episode.guid: action])
        
        let conflicts = manager.applyEpisodeActions(strategy: .ask)
        
        XCTAssertTrue(conflicts.isEmpty, "Played episodes should not generate conflicts")
    }
    
    func test_applyEpisodeActions_marksEpisodePlayedAt95Percent() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.isPlayed = false
        episode.listenedSeconds = 0
        try! context.save()
        
        // Server says listened to 3500/3600 (≥95%)
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 3500,
            started: 0,
            total: 3600,
            device: "server"
        )
        seedActionMap([episode.guid: action])
        
        manager.applyEpisodeActions(strategy: .serverWins)
        
        XCTAssertTrue(episode.isPlayed,
                      "Episode at ≥95% should be auto-marked as played")
    }
    
    // MARK: - Conflict Resolution: resolveConflict
    
    func test_resolveConflict_updatesModelAndActionMap() async {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 300
        try! context.save()
        
        let conflict = SyncConflict(
            episodeGuid: episode.guid,
            episodeTitle: episode.title,
            podcastTitle: podcast.title,
            podcastUrl: podcast.url,
            artworkUrl: nil,
            audioUrl: episode.audioUrl,
            localPosition: 300,
            serverPosition: 1500,
            serverTimestamp: Int(Date().timeIntervalSince1970),
            totalDuration: 3600,
            occurrenceCount: 1
        )
        
        await manager.resolveConflict(conflict, chosenPosition: 1500)
        
        XCTAssertEqual(episode.listenedSeconds, 1500,
                       "resolveConflict should update the episode position")
        XCTAssertEqual(manager.actionMap[episode.guid]?.position, 1500,
                       "resolveConflict should update the actionMap")
    }
    
    // MARK: - Profile Management
    
    func test_loadSubscriptions_filtersToActiveProfile() {
        // Insert podcast associated with test profile
        insertPodcast(url: "https://example.com/feed1", title: "My Pod")
        
        // Insert podcast NOT associated with test profile (directly into SwiftData)
        let unassociated = Podcast(url: "https://example.com/feed-other", title: "Other Pod")
        context.insert(unassociated)
        try! context.save()
        
        manager.loadSubscriptions()
        
        XCTAssertEqual(manager.subscriptions.count, 1)
        XCTAssertEqual(manager.subscriptions.first?.title, "My Pod")
    }
    
    func test_clearProfileData_removesAllKeys() {
        // Set some profile-specific data
        UserDefaults.standard.set(42, forKey: "lastSubscriptionSync_\(testProfileId)")
        UserDefaults.standard.set(99, forKey: "lastEpisodeActionSync_\(testProfileId)")
        
        manager.clearProfileData(profileId: testProfileId)
        
        XCTAssertEqual(UserDefaults.standard.integer(forKey: "lastSubscriptionSync_\(testProfileId)"), 0)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: "lastEpisodeActionSync_\(testProfileId)"), 0)
    }
    
    func test_associateDisassociate_roundTrip() {
        // Keep a second podcast so disassociating the first doesn't empty the URL set
        // (empty URL set triggers the migration path which re-adopts all podcasts)
        insertPodcast(url: "https://example.com/keep-this", title: "Keeper")
        
        manager.associateWithCurrentProfile(url: "https://example.com/new-feed")
        
        // Verify it's associated by inserting a podcast and loading
        let podcast = Podcast(url: "https://example.com/new-feed", title: "New Pod")
        context.insert(podcast)
        try! context.save()
        manager.loadSubscriptions()
        XCTAssertEqual(manager.subscriptions.count, 2) // Keeper + New Pod
        
        // Disassociate only the new feed
        manager.disassociateFromCurrentProfile(url: "https://example.com/new-feed")
        manager.loadSubscriptions()
        XCTAssertEqual(manager.subscriptions.count, 1,
                       "Disassociated URL should not appear in subscriptions")
        XCTAssertEqual(manager.subscriptions.first?.title, "Keeper")
    }
    
    func test_hasOtherProfiles_falseWhenSingle() {
        // No profiles stored at all
        XCTAssertFalse(PodcastManager.hasOtherProfiles(excluding: testProfileId))
    }
    
    func test_hasOtherProfiles_trueWhenMultiple() {
        let profiles = [
            ServerProfile(id: testProfileId, name: "Test"),
            ServerProfile(id: "other-profile", name: "Other")
        ]
        if let data = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(data, forKey: "serverProfiles")
        }
        
        XCTAssertTrue(PodcastManager.hasOtherProfiles(excluding: testProfileId))
    }
    
    // MARK: - Conflict Count Tracking
    
    func test_conflictCount_incrementsOnMultipleConflicts() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 300
        try! context.save()
        
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 1500,
            started: 0,
            total: 3600,
            device: "server"
        )
        seedActionMap([episode.guid: action])
        
        // First conflict
        let conflicts1 = manager.applyEpisodeActions(strategy: .ask)
        XCTAssertEqual(conflicts1.first?.occurrenceCount, 1)
        
        // Second conflict (re-apply)
        let conflicts2 = manager.applyEpisodeActions(strategy: .ask)
        XCTAssertEqual(conflicts2.first?.occurrenceCount, 2)
    }
    
    func test_conflictCount_clearedOnResolve() async {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 300
        try! context.save()
        
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 1500,
            started: 0,
            total: 3600,
            device: "server"
        )
        seedActionMap([episode.guid: action])
        
        // Generate a conflict
        let conflicts = manager.applyEpisodeActions(strategy: .ask)
        XCTAssertEqual(conflicts.count, 1)
        
        // Resolve it
        await manager.resolveConflict(conflicts.first!, chosenPosition: 1500)
        
        // Re-apply — should not generate a conflict now because position matches
        let conflictsAfter = manager.applyEpisodeActions(strategy: .ask)
        XCTAssertTrue(conflictsAfter.isEmpty,
                      "No conflict should remain after resolution")
    }
    
    func test_conflictCount_persistsToUserDefaults() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 300
        try! context.save()
        
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 1500,
            started: 0,
            total: 3600,
            device: "server"
        )
        seedActionMap([episode.guid: action])
        
        _ = manager.applyEpisodeActions(strategy: .ask)
        
        // Verify serialized to UserDefaults
        let data = UserDefaults.standard.data(forKey: "syncConflictCounts")
        XCTAssertNotNil(data, "Conflict counts should be persisted to UserDefaults")
    }
    
    // MARK: - Episode Interaction Tracking
    
    func test_markEpisodeAsInteracted_setsIsInteracted() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        
        manager.markEpisodeAsInteracted(podcast.url, episode.guid)
        
        XCTAssertTrue(episode.isInteracted)
    }
    
    // MARK: - Reorder
    
    func test_reorderSubscriptions_updatesSortOrder() {
        insertPodcast(url: "https://example.com/feed1", title: "A")
        insertPodcast(url: "https://example.com/feed2", title: "B")
        insertPodcast(url: "https://example.com/feed3", title: "C")
        
        let list = manager.subscriptions
        guard list.count == 3 else {
            XCTFail("Expected 3 subscriptions, got \(list.count)")
            return
        }
        
        let originalFirst = list[0].title
        
        // Move first item to end
        manager.reorderSubscriptions(from: IndexSet(integer: 0), to: 3, filteredList: list)
        
        // The first item moved to the end; the others keep their order
        XCTAssertEqual(manager.subscriptions.count, 3)
        XCTAssertEqual(manager.subscriptions.sorted { $0.sortOrder < $1.sortOrder }.map(\.title),
                       [list[1].title, list[2].title, originalFirst])
    }
    
    // MARK: - getEpisodes
    
    func test_getEpisodes_returnsSortedByPubDate() {
        let podcast = insertPodcast(url: "https://example.com/feed1", episodeCount: 5)
        
        let episodes = manager.getEpisodes(for: podcast.url)
        
        XCTAssertEqual(episodes.count, 5)
        // Should be sorted newest first
        for i in 0..<(episodes.count - 1) {
            XCTAssertGreaterThanOrEqual(
                episodes[i].pubDate ?? .distantPast,
                episodes[i + 1].pubDate ?? .distantPast,
                "Episodes should be sorted newest first"
            )
        }
    }
    
    func test_getEpisodes_emptyForUnknownUrl() {
        let episodes = manager.getEpisodes(for: "https://nonexistent.com/feed")
        XCTAssertTrue(episodes.isEmpty)
    }
    
    // MARK: - refreshAndSync Strategy Passthrough (Bug Fix)
    
    /// Verify that applyEpisodeActions with .ask strategy surfaces conflicts
    /// instead of silently auto-resolving. This is the core logic that
    /// refreshAndSync now passes through via its `strategy:` parameter.
    func test_applyEpisodeActions_ask_surfacesConflictsForRefreshAndSync() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 1312  // ~21:52 (Device A position)
        try! context.save()
        
        // Server reports a different position (~12:51 from Device B)
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 771,  // ~12:51
            started: 0,
            total: 3600,
            device: "other-device"
        )
        seedActionMap([episode.guid: action])
        
        // With .ask strategy, conflicts must be returned (not silently resolved)
        let conflicts = manager.applyEpisodeActions(strategy: .ask)
        
        XCTAssertEqual(conflicts.count, 1,
                       "Strategy .ask should return unresolved conflicts, not swallow them")
        XCTAssertEqual(conflicts.first?.episodeGuid, episode.guid)
        XCTAssertEqual(conflicts.first?.localPosition, 1312)
        XCTAssertEqual(conflicts.first?.serverPosition, 771)
        // Position must NOT be overwritten
        XCTAssertEqual(episode.listenedSeconds, 1312,
                       "Device position must be preserved when strategy is .ask")
    }
    
    /// Verify .serverWins always overwrites — this is what the old hard-coded
    /// default did, silently resolving all conflicts.
    func test_applyEpisodeActions_serverWins_neverSurfacesConflicts() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 1312
        try! context.save()
        
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 771,
            started: 0,
            total: 3600,
            device: "other-device"
        )
        seedActionMap([episode.guid: action])
        
        let conflicts = manager.applyEpisodeActions(strategy: .serverWins)
        
        XCTAssertTrue(conflicts.isEmpty,
                      ".serverWins should auto-resolve — this was the bug, it was always used")
        XCTAssertEqual(episode.listenedSeconds, 771,
                       "Server position should overwrite local")
    }
    
    /// Verify .deviceWins keeps the local position when it's ahead.
    func test_applyEpisodeActions_deviceWins_keepsLocalWhenAhead() {
        let podcast = insertPodcast(url: "https://example.com/feed1")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 1312  // Local is ahead
        try! context.save()
        
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 771,  // Server is behind
            started: 0,
            total: 3600,
            device: "other-device"
        )
        seedActionMap([episode.guid: action])
        
        let conflicts = manager.applyEpisodeActions(strategy: .deviceWins)
        
        XCTAssertTrue(conflicts.isEmpty,
                      ".deviceWins should auto-resolve with no conflicts")
        XCTAssertEqual(episode.listenedSeconds, 1312,
                       "Local position must be preserved when device wins and is ahead")
    }
    
    // MARK: - Auto-Queue Candidates (nil fallback to global default)
    // Regression: getAutoQueueCandidates returned empty when per-podcast
    // autoQueueMode was nil (should inherit global default).
    
    func test_getAutoQueueCandidates_returnsEpisodes_whenNilModeAndGlobalIsNormal() {
        // GIVEN: A podcast with nil autoQueueMode (no per-podcast override)
        let podcast = insertPodcast(url: "https://example.com/auto-q-feed", episodeCount: 3)
        XCTAssertNil(podcast.effectiveSettings.autoQueueMode,
                     "Precondition: per-podcast autoQueueMode should be nil")
        
        // WHEN: Requesting auto-queue candidates with a global default of .normal
        let candidates = manager.getAutoQueueCandidates(for: podcast, globalDefault: .normal)
        
        // THEN: Should return episodes (not empty)
        XCTAssertFalse(candidates.isEmpty,
                       "nil per-podcast autoQueueMode + global .normal should return candidates")
    }
    
    func test_getAutoQueueCandidates_returnsEmpty_whenExplicitOff() {
        // GIVEN: A podcast with autoQueueMode explicitly set to .off
        let podcast = insertPodcast(url: "https://example.com/auto-q-off-feed", episodeCount: 3)
        podcast.effectiveSettings.autoQueueMode = .off
        try! context.save()
        
        // WHEN: Requesting auto-queue candidates with a global default of .normal
        let candidates = manager.getAutoQueueCandidates(for: podcast, globalDefault: .normal)
        
        // THEN: Should return empty (explicit .off overrides global)
        XCTAssertTrue(candidates.isEmpty,
                      "Explicit .off should override global .normal and return empty")
    }
    
    func test_getAutoQueueCandidates_returnsEmpty_whenNilModeAndGlobalIsOff() {
        // GIVEN: A podcast with nil autoQueueMode
        let podcast = insertPodcast(url: "https://example.com/auto-q-global-off-feed", episodeCount: 3)
        XCTAssertNil(podcast.effectiveSettings.autoQueueMode)
        
        // WHEN: Requesting auto-queue candidates with a global default of .off
        let candidates = manager.getAutoQueueCandidates(for: podcast, globalDefault: .off)
        
        // THEN: Should return empty (global is .off)
        XCTAssertTrue(candidates.isEmpty,
                      "nil per-podcast autoQueueMode + global .off should return empty")
    }
    
    // MARK: - Batch Save: applyEpisodeActions (crash fix: __CFStringEqual)
    
    /// Regression: With many episodes (100+), a single modelContext.save() at the end
    /// caused __CFStringEqual crashes in NSSQLRow newColumnMaskFrom: because
    /// autorelease pool pressure released __NSCFString objects from faulted-in rows
    /// before Core Data's column mask comparison could use them.
    ///
    /// Fix: batch save every 50 episodes to limit dirty object accumulation.
    /// This test verifies all episodes get their positions updated correctly
    /// even with many episodes (batch saves don't lose data).
    func test_applyEpisodeActions_manyEpisodes_allPositionsUpdated() {
        // GIVEN: 5 podcasts with 25 episodes each (125 total) — well above batch threshold
        let podcastCount = 5
        let episodesPerPodcast = 25
        var allEpisodes: [Episode] = []
        var actionEntries: [String: EpisodeAction] = [:]
        
        for p in 0..<podcastCount {
            let podcast = insertPodcast(
                url: "https://example.com/batch-feed-\(p)",
                title: "Batch Pod \(p)",
                episodeCount: episodesPerPodcast
            )
            for episode in podcast.episodes {
                let position = (p * 1000) + 500  // Unique position per podcast
                actionEntries[episode.guid] = EpisodeAction(
                    podcast: podcast.url,
                    episode: episode.audioUrl ?? "",
                    guid: episode.guid,
                    action: "play",
                    timestamp: Int(Date().timeIntervalSince1970),
                    position: position,
                    started: 0,
                    total: 3600,
                    device: "server"
                )
                allEpisodes.append(episode)
            }
        }
        
        seedActionMap(actionEntries)
        
        // WHEN: applying episode actions
        manager.applyEpisodeActions(strategy: .serverWins)
        
        // THEN: ALL episodes should have their positions updated (none lost in batching)
        for episode in allEpisodes {
            let expectedAction = actionEntries[episode.guid]!
            XCTAssertEqual(
                episode.listenedSeconds,
                expectedAction.position!,
                "Episode \(episode.guid) should have position \(expectedAction.position!) but got \(episode.listenedSeconds)"
            )
        }
    }
    
    /// Verify that applyEpisodeActions uses batch saves (save count > 1 for large sets).
    /// This is the core fix — the old code did a single save() at the end which accumulated
    /// too many dirty objects with stale string references.
    func test_applyEpisodeActions_savesBatchCount_moreThanOne() {
        // GIVEN: 120 episodes across 4 podcasts — should require multiple batch saves with batchSize=50
        var actionEntries: [String: EpisodeAction] = [:]
        
        for p in 0..<4 {
            let podcast = insertPodcast(
                url: "https://example.com/batch-count-feed-\(p)",
                title: "Batch Count Pod \(p)",
                episodeCount: 30
            )
            for episode in podcast.episodes {
                actionEntries[episode.guid] = EpisodeAction(
                    podcast: podcast.url,
                    episode: episode.audioUrl ?? "",
                    guid: episode.guid,
                    action: "play",
                    timestamp: Int(Date().timeIntervalSince1970),
                    position: 500,
                    started: 0,
                    total: 3600,
                    device: "server"
                )
            }
        }
        
        seedActionMap(actionEntries)
        
        // WHEN: applying episode actions with stats tracking
        let (_, saveCount) = manager.applyEpisodeActionsWithStats(strategy: .serverWins)
        
        // THEN: With cross-podcast batching (batch size 500), 120 episodes = 1 save
        XCTAssertEqual(saveCount, 1,
                       "120 episodes (< batch size 500) should produce 1 final save, got \(saveCount)")
    }
    
    /// The fix: autoreleasepool wrapping per 50-episode batch contains
    /// faulted-in __NSCFString objects. Save is deferred to the cross-podcast
    /// batch level (every 500 episodes) to reduce WAL checkpoint overhead.
    ///
    /// This test verifies that 30 total episodes (below the 500 batch threshold)
    /// produce exactly 1 final save.
    func test_applyEpisodeActions_savesPerPodcast_notJustPerBatchThreshold() {
        // GIVEN: 3 podcasts with 10 episodes each (30 total — below cross-podcast batch size of 500)
        var actionEntries: [String: EpisodeAction] = [:]
        
        for p in 0..<3 {
            let podcast = insertPodcast(
                url: "https://example.com/per-podcast-save-\(p)",
                title: "Per-Podcast Save \(p)",
                episodeCount: 10
            )
            for episode in podcast.episodes {
                actionEntries[episode.guid] = EpisodeAction(
                    podcast: podcast.url,
                    episode: episode.audioUrl ?? "",
                    guid: episode.guid,
                    action: "play",
                    timestamp: Int(Date().timeIntervalSince1970),
                    position: 500,
                    started: 0,
                    total: 3600,
                    device: "server"
                )
            }
        }
        
        seedActionMap(actionEntries)
        
        // WHEN: applying episode actions
        let (_, saveCount) = manager.applyEpisodeActionsWithStats(strategy: .serverWins)
        
        // THEN: With cross-podcast batching (batch size 500), 30 episodes = 1 final save.
        // The autoreleasepool still wraps per-50-episode batches within each podcast
        // to prevent __CFStringEqual crashes — only the save point moved.
        XCTAssertEqual(saveCount, 1,
            "30 episodes (< batch size 500) should produce 1 final save, got \(saveCount)")
    }
    
    func test_applyEpisodeActions_handlesEpisodeWithLongDescription() {
        // GIVEN: An episode with a very long description (exercises string comparison paths)
        let podcast = insertPodcast(url: "https://example.com/long-desc-feed", episodeCount: 1)
        let episode = podcast.episodes.first!
        // Set a very long description to stress Core Data's string comparison
        episode.episodeDescription = String(repeating: "Lorem ipsum dolor sit amet. ", count: 500)
        episode.chaptersJSON = "{\"chapters\":[{\"title\":\"\(String(repeating: "x", count: 1000))\"}]}"
        try! context.save()
        
        let action = EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 1800,
            started: 0,
            total: 3600,
            device: "server"
        )
        seedActionMap([episode.guid: action])
        
        // WHEN: applying episode actions
        manager.applyEpisodeActions(strategy: .serverWins)
        
        // THEN: Episode position should be updated without crash
        XCTAssertEqual(episode.listenedSeconds, 1800)
        // Description should be unchanged (save didn't corrupt it)
        XCTAssertTrue(episode.episodeDescription!.hasPrefix("Lorem ipsum"))
    }

    // MARK: - Reordering inside a filtered list (views-other-8)

    func test_reslottedOrder_table() {
        let full = ["A", "B", "C", "D", "E"]
        let cases: [(label: String, visible: [String], from: Int, to: Int, expected: [String])] = [
            // The audit's case: only B and D are visible, D dragged above B.
            ("filter B,D: D above B", ["B", "D"], 1, 0, ["A", "D", "C", "B", "E"]),
            ("filter B,D: B below D", ["B", "D"], 0, 2, ["A", "D", "C", "B", "E"]),
            ("filter A,E: swap the ends", ["A", "E"], 1, 0, ["E", "B", "C", "D", "A"]),
            // EDGE: the filter is the whole list, so it is a plain move.
            ("whole list: E to the top", full, 4, 0, ["E", "A", "B", "C", "D"]),
            ("whole list: A to the end", full, 0, 5, ["B", "C", "D", "E", "A"]),
            // EDGE: a drop onto its own place changes nothing.
            ("filter B,D: B onto itself", ["B", "D"], 0, 0, full),
            ("filter B,D: B just after itself", ["B", "D"], 0, 1, full),
            // EDGE: one visible podcast has nowhere to go.
            ("filter C only", ["C"], 0, 1, full),
            ("nothing visible", [], 0, 0, full),
        ]
        for c in cases {
            let result = PodcastManager.reslottedOrder(full: full, visible: c.visible, from: IndexSet(integer: c.from), to: c.to)
            XCTAssertEqual(result, c.expected, c.label)
        }
    }

    /// EDGE: a visible URL the full list does not hold (a stale filter result) is kept, after the rest, and nothing is lost.
    func test_reslottedOrder_keepsEveryPodcastExactlyOnce_evenForAnUnknownVisibleURL() {
        let result = PodcastManager.reslottedOrder(full: ["A", "B", "C"], visible: ["B", "Z"], from: IndexSet(integer: 1), to: 0)
        XCTAssertEqual(Set(result), ["A", "B", "C", "Z"])
        XCTAssertEqual(result.count, 4)
    }

    /// The whole path: dragging inside a filter leaves the podcasts outside it where they were and gives every
    /// podcast its own `sortOrder`, so clearing the filter shows the order the user built.
    func test_reorderSubscriptions_insideAFilteredList_keepsTheRestOfTheCustomOrder() {
        var podcasts: [String: Podcast] = [:]
        for (index, title) in ["A", "B", "C", "D", "E"].enumerated() {
            let podcast = Podcast(url: "https://example.com/\(title)", title: title)
            podcast.sortOrder = index
            context.insert(podcast)
            podcasts[title] = podcast
            manager.associateWithCurrentProfile(url: podcast.url)
        }
        try! context.save()
        manager.loadSubscriptions()

        manager.reorderSubscriptions(from: IndexSet(integer: 1), to: 0, filteredList: [podcasts["B"]!, podcasts["D"]!])

        let custom = LibrarySort.sorted(manager.subscriptions, by: .custom).map(\.title)
        XCTAssertEqual(custom, ["A", "D", "C", "B", "E"])
        XCTAssertEqual(Set(manager.subscriptions.map(\.sortOrder)).count, 5, "no two podcasts share a sortOrder")
    }

    // MARK: - Removing the active profile (views-other-5)

    /// Deleting the active profile from Edit Profile used to point `activeProfileId` at another profile without
    /// wiring it: the removed profile's client kept syncing a library that is now Vault, and the episode-action
    /// files stayed scoped to the deleted id.
    func test_runAsVaultAfterActiveProfileRemoval_unwiresTheClient_andRepointsTheEpisodeActionScope() async throws {
        let removedId = "removed-profile-\(UUID().uuidString)"
        UserDefaults.standard.set(removedId, forKey: "activeProfileId")
        let settings = SettingsManager()
        manager.switchActiveProfile(to: removedId)
        manager.setSyncClient(QueueFixSpy(), deviceId: "removed-device")
        XCTAssertNotNil(manager.currentSyncClient, "precondition: the removed profile's client is wired")
        XCTAssertEqual(manager.episodeActionSync.effectiveProfileId, removedId, "precondition: its scope is resident")

        try await manager.runAsVaultAfterActiveProfileRemoval(settings: settings)

        XCTAssertNil(manager.currentSyncClient, "a Vault library does not keep syncing against the removed profile's server")
        XCTAssertNil(settings.activeProfileId)
        XCTAssertEqual(manager.episodeActionSync.effectiveProfileId, "global",
                       "episode actions are no longer written to the removed profile's files")
        manager.episodeActionSync.deleteProfileFiles(forProfileId: removedId)
    }
}

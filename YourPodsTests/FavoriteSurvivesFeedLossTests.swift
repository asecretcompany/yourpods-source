import XCTest
import SwiftData
@testable import YourPods

// A favorited episode must survive its feed entry disappearing.
//
// The star was always safe (GUID-keyed, so unsubscribing could not destroy it) but the
// Favorites LIST was a feed join, so a star with no live `Episode` row silently vanished
// from it. These classes pin the fix from the bottom up: what the star remembers and how
// that is persisted (including from the older GUID-only form), how it is captured,
// backfilled and received from the server, how the list is built from the stars rather
// than the feed, and the two invariants both platforms hold — starring never touches
// hidden or played, and marking played never clears a star.

// MARK: - Shared fixture

@MainActor
class FavoriteStoreTestCase: XCTestCase {
    var container: ModelContainer!
    var context: ModelContext!
    var podcastManager: PodcastManager!
    var sync: EpisodeActionSyncService { podcastManager.episodeActionSync }

    static let feedUrl = "https://example.com/feed.xml"
    static let audioUrl = "https://cdn.example.com/ep-1.mp3"
    static let pubDate = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUp() async throws {
        try await super.setUp()
        Self.clearFavoriteDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        podcastManager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        Self.clearFavoriteDefaults()
        if usesYourPodsProfile {
            for key in ["activeProfileId", "serverProfiles"] { UserDefaults.standard.removeObject(forKey: key) }
        }
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private var usesYourPodsProfile = false

    /// Makes a YourPods profile the active one, for a test of a pending push: only that profile's sync drains them,
    /// so only it records them.
    func useYourPodsProfile() throws {
        let profile = ServerProfile(id: "favorite-store-test", name: "Favorites test", baseUrl: "https://sync.example.com",
                                    username: "u", deviceId: "test-device", profileType: .yourpodsPro)
        UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        UserDefaults.standard.set(profile.id, forKey: "activeProfileId")
        usesYourPodsProfile = true
        podcastManager.settingsManager = SettingsManager()
    }

    static func clearFavoriteDefaults() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: FavoriteEpisodesPersistence.guidsKey)
        defaults.removeObject(forKey: FavoriteEpisodesPersistence.snapshotsKey)
        defaults.removeObject(forKey: "hiddenEpisodeGuids")
        defaults.removeObject(forKey: "episodeActionMap")
        // Profile-scoped durable records a `.serverDelta` apply skips on — see
        // FavoriteStateObservationTests for why these are cleared by prefix.
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("pendingHiddenPushes_") || key.hasPrefix("pendingFavoritePushes_") {
            defaults.removeObject(forKey: key)
        }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("pendingSubscriptionRemovals_") {
            let remaining = (defaults.stringArray(forKey: key) ?? []).filter { $0 != feedUrl }
            defaults.set(remaining, forKey: key)
        }
    }

    /// A subscribed show with one episode, as a feed refresh leaves it.
    @discardableResult
    func makeSubscribedEpisode(guid: String = "ep-guid-1", audioUrl: String? = audioUrl,
                               title: String = "The Episode") -> Episode {
        let podcast = Podcast(url: Self.feedUrl, title: "The Show", logoUrl: "https://img.example.com/show.jpg")
        context.insert(podcast)
        let episode = Episode(guid: guid, title: title, audioUrl: audioUrl, pubDate: Self.pubDate,
                              imageUrl: "https://img.example.com/ep.jpg", durationSeconds: 1800)
        episode.podcast = podcast
        podcast.episodes.append(episode)
        context.insert(episode)
        podcastManager.subscriptions = [podcast]
        return episode
    }

    /// A `/playback/recent` row, decoded through the real parser. `podcastUrl: ""` is a
    /// row whose show is unknown — the decoder requires the key, and reads empty as absent.
    func recentRow(guid: String?, url: String, favorited: Bool?, title: String? = nil,
                   podcastTitle: String? = nil, artUrl: String? = nil,
                   podcastUrl: String = FavoriteStoreTestCase.feedUrl) throws -> [FavoriteStateChange] {
        var row: [String: Any] = [
            "podcastUrl": podcastUrl, "episodeUrl": url, "positionSec": 0, "durationSec": 2400,
            "nowPlaying": false,
        ]
        if let guid { row["episodeGuid"] = guid }
        if let favorited { row["favorited"] = favorited }
        if let title { row["title"] = title }
        if let podcastTitle { row["podcastTitle"] = podcastTitle }
        if let artUrl { row["artUrl"] = artUrl }
        let data = try JSONSerialization.data(withJSONObject: ["states": [row], "timestamp": "2026-09-25T12:00:00Z"])
        return try YourPodsProClient.parseRecentResponse(data).favorited
    }
}

// MARK: - Persistence and the migration from GUID-only data

final class FavoriteSnapshotPersistenceTests: FavoriteStoreTestCase {

    /// The exact bytes every build before this fix wrote: a JSON array of GUIDs, nothing else.
    private static let legacyGuidsData = Data(#"["legacy-a","legacy-b"]"#.utf8)

    func test_legacyGuidOnlyData_decodesLosslessly() {
        let decoded = FavoriteEpisodesPersistence.decode(guidsData: Self.legacyGuidsData, snapshotsData: nil)

        XCTAssertEqual(decoded?.guids, ["legacy-a", "legacy-b"], "a star written by an older build was lost")
        XCTAssertEqual(decoded?.snapshots, [:])
    }

    /// Migration end to end: old data on disk → launch → a live episode backfills its
    /// snapshot → persisted. Afterwards the GUID key still decodes the way an OLDER build
    /// reads it, so rolling back loses nothing either.
    func test_migrationFromTheLegacyForm_throughTheService() throws {
        UserDefaults.standard.set(Self.legacyGuidsData, forKey: FavoriteEpisodesPersistence.guidsKey)
        makeSubscribedEpisode(guid: "legacy-a")

        sync.loadFavoriteGuids()
        XCTAssertTrue(sync.isFavorite(guid: "legacy-a"))
        XCTAssertTrue(sync.isFavorite(guid: "legacy-b"))
        XCTAssertNil(sync.favoriteSnapshot(guid: "legacy-a"), "precondition: legacy stars remember nothing")

        podcastManager.backfillFavoriteSnapshots()

        let guidsData = try XCTUnwrap(UserDefaults.standard.data(forKey: FavoriteEpisodesPersistence.guidsKey))
        XCTAssertEqual(try JSONDecoder().decode(Set<String>.self, from: guidsData), ["legacy-a", "legacy-b"],
                       "the GUID key no longer decodes as the plain set older builds read")
        let reloaded = FavoriteEpisodesPersistence.decode(
            guidsData: guidsData,
            snapshotsData: UserDefaults.standard.data(forKey: FavoriteEpisodesPersistence.snapshotsKey))
        XCTAssertEqual(reloaded?.snapshots["legacy-a"]?.title, "The Episode", "the backfill was not persisted")
        XCTAssertNil(reloaded?.snapshots["legacy-b"], "no live episode, nothing to backfill — and nothing invented")
    }

    func test_snapshotsRoundTrip() throws {
        let snapshot = FavoriteEpisodeSnapshot(title: "T", podcastTitle: "P", podcastUrl: "https://f",
                                               artworkUrl: "https://a", episodeUrl: "https://e",
                                               pubDate: Self.pubDate, durationSeconds: 61)
        let encoded = try XCTUnwrap(FavoriteEpisodesPersistence.encode(guids: ["g"], snapshots: ["g": snapshot]))
        let decoded = FavoriteEpisodesPersistence.decode(guidsData: encoded.guidsData, snapshotsData: encoded.snapshotsData)

        XCTAssertEqual(decoded?.guids, ["g"])
        XCTAssertEqual(decoded?.snapshots["g"], snapshot)
    }

    /// A snapshot only describes a star; one with no star behind it is dropped.
    func test_EDGE_aSnapshotWithNoStar_isDropped() throws {
        let encoded = try XCTUnwrap(FavoriteEpisodesPersistence.encode(
            guids: ["g"], snapshots: ["g": .init(title: "kept"), "orphan": .init(title: "dropped")]))
        let decoded = FavoriteEpisodesPersistence.decode(guidsData: encoded.guidsData, snapshotsData: encoded.snapshotsData)

        XCTAssertEqual(decoded?.snapshots.keys.sorted(), ["g"])
    }

    /// Bad snapshot data costs the snapshots, never a star.
    func test_EDGE_corruptSnapshotData_keepsEveryStar() {
        let decoded = FavoriteEpisodesPersistence.decode(guidsData: Self.legacyGuidsData,
                                                         snapshotsData: Data("not json".utf8))

        XCTAssertEqual(decoded?.guids, ["legacy-a", "legacy-b"])
        XCTAssertEqual(decoded?.snapshots, [:])
    }

    func test_merge_newerFieldsWin_andAbsentOnesKeepWhatIsKnown() {
        let known = FavoriteEpisodeSnapshot(title: "Old title", podcastTitle: "Show", episodeUrl: "https://e", durationSeconds: 60)
        let cases: [(newer: FavoriteEpisodeSnapshot, expected: FavoriteEpisodeSnapshot, why: String)] = [
            (.init(title: "New title"),
             .init(title: "New title", podcastTitle: "Show", episodeUrl: "https://e", durationSeconds: 60),
             "a newer title replaces the old one; everything else is kept"),
            (.init(),
             known,
             "a bare server star (nothing but its key) must not blank what the star already knows"),
            (.init(title: ""),
             known,
             "EDGE: an empty string is not information"),
            (.init(artworkUrl: "https://a", durationSeconds: 90),
             .init(title: "Old title", podcastTitle: "Show", artworkUrl: "https://a", episodeUrl: "https://e", durationSeconds: 90),
             "new fields are added, changed ones replaced"),
        ]
        for c in cases {
            XCTAssertEqual(known.merged(with: c.newer), c.expected, c.why)
        }
    }
}

// MARK: - Capture, backfill, and surviving the Episode's deletion

final class FavoriteSnapshotCaptureTests: FavoriteStoreTestCase {

    func test_starringAnEpisode_remembersWhatTheListNeeds() {
        let episode = makeSubscribedEpisode()

        podcastManager.toggleFavorite(episode: episode)

        XCTAssertEqual(sync.favoriteSnapshot(guid: episode.guid), FavoriteEpisodeSnapshot(
            title: "The Episode", podcastTitle: "The Show", podcastUrl: Self.feedUrl,
            artworkUrl: "https://img.example.com/ep.jpg", episodeUrl: Self.audioUrl,
            pubDate: Self.pubDate, durationSeconds: 1800))
    }

    func test_unstarring_forgetsTheSnapshot() {
        let episode = makeSubscribedEpisode()
        podcastManager.toggleFavorite(episode: episode)

        podcastManager.toggleFavorite(episode: episode)

        XCTAssertFalse(sync.isFavorite(guid: episode.guid))
        XCTAssertNil(sync.favoriteSnapshot(guid: episode.guid))
    }

    /// Today's GUID-only stars have to be protected before their feed entry disappears.
    func test_backfill_givesALegacyStarItsEpisodesMetadata() {
        let episode = makeSubscribedEpisode()
        sync.applyFavoriteChanges([FavoriteStateChange(guid: episode.guid, favorited: true)], origin: .localUserAction)
        XCTAssertNil(sync.favoriteSnapshot(guid: episode.guid), "precondition: a star with no snapshot")

        podcastManager.backfillFavoriteSnapshots()

        XCTAssertEqual(sync.favoriteSnapshot(guid: episode.guid)?.title, "The Episode")
        XCTAssertEqual(sync.favoriteSnapshot(guid: episode.guid)?.episodeUrl, Self.audioUrl)
    }

    /// The backfill never invents a star — it only describes existing ones.
    func test_backfill_doesNotStarAnything() {
        makeSubscribedEpisode()

        podcastManager.backfillFavoriteSnapshots()

        XCTAssertTrue(sync.favoriteEpisodeGuids.isEmpty)
        XCTAssertTrue(sync.favoriteSnapshots.isEmpty)
    }

    /// Scenario: star, unsubscribe (cascade-deletes the Episode), and the star is still
    /// in Favorites — drawn from what it remembers.
    func test_Scenario_aStarSurvivesUnsubscribing_andStillRenders() async {
        let episode = makeSubscribedEpisode()
        let guid = episode.guid
        podcastManager.toggleFavorite(episode: episode)
        let podcast = try! XCTUnwrap(episode.podcast)

        await podcastManager.removeSubscription(podcast)

        XCTAssertTrue(sync.isFavorite(guid: guid), "unsubscribing destroyed the star")
        XCTAssertTrue(podcastManager.favoriteLibraryEpisodes().isEmpty, "precondition: the Episode row is gone")
        let list = FavoritesList.build(favoriteGuids: sync.favoriteEpisodeGuids, snapshots: sync.favoriteSnapshots,
                                       liveEpisodes: podcastManager.favoriteLibraryEpisodes(),
                                       isDownloaded: { _ in false }, isHidden: { _ in false })
        XCTAssertEqual(list.stored.map(\.id), [guid], "the star fell out of the Favorites list")
        XCTAssertEqual(list.stored.first?.title, "The Episode")
        XCTAssertEqual(list.stored.first?.audioUrl, Self.audioUrl, "the fallback row cannot be played")
    }

    /// A legacy star (no snapshot yet) on a show being unsubscribed is described from the
    /// Episode BEFORE the delete — the last moment anything knows its title.
    func test_unsubscribing_backfillsALegacyStarBeforeTheEpisodeIsDeleted() async {
        let episode = makeSubscribedEpisode()
        let guid = episode.guid
        sync.applyFavoriteChanges([FavoriteStateChange(guid: guid, favorited: true)], origin: .localUserAction)
        let podcast = try! XCTUnwrap(episode.podcast)

        await podcastManager.removeSubscription(podcast)

        XCTAssertEqual(sync.favoriteSnapshot(guid: guid)?.title, "The Episode")
    }

    func test_favoriteLibraryEpisodes_returnsTheStarredSubscribedEpisodes() {
        let starred = makeSubscribedEpisode(guid: "starred")
        let podcast = try! XCTUnwrap(starred.podcast)
        let other = Episode(guid: "not-starred", title: "Other", audioUrl: "https://cdn.example.com/o.mp3")
        other.podcast = podcast
        podcast.episodes.append(other)
        context.insert(other)
        podcastManager.toggleFavorite(episode: starred)

        XCTAssertEqual(podcastManager.favoriteLibraryEpisodes().map(\.guid), ["starred"])
    }
}

// MARK: - Stars that arrive from the server

final class FavoriteServerMetadataTests: FavoriteStoreTestCase {

    func test_aServerStar_carriesTheRowsOwnMetadata() throws {
        let changes = try recentRow(guid: "g", url: "https://cdn.example.com/g.mp3", favorited: true,
                                    title: "Remote title", podcastTitle: "Remote show", artUrl: "https://img.example.com/r.jpg")

        XCTAssertEqual(changes.first?.snapshot, FavoriteEpisodeSnapshot(
            title: "Remote title", podcastTitle: "Remote show", podcastUrl: Self.feedUrl,
            artworkUrl: "https://img.example.com/r.jpg", episodeUrl: "https://cdn.example.com/g.mp3",
            durationSeconds: 2400))
    }

    /// A bare star (`POST /episodes/favorite` writes no title) still remembers its URL,
    /// which is what makes the fallback row playable.
    func test_EDGE_aBareServerStar_remembersItsURL() throws {
        let changes = try recentRow(guid: nil, url: "https://cdn.example.com/bare.mp3", favorited: true)

        XCTAssertEqual(changes.first?.snapshot?.episodeUrl, "https://cdn.example.com/bare.mp3")
        XCTAssertNil(changes.first?.snapshot?.title)
    }

    func test_aServerStarForAnEpisodeThisDeviceNeverHad_isRememberedAndListed() throws {
        let changes = try recentRow(guid: "remote-only", url: "https://cdn.example.com/r.mp3", favorited: true,
                                    title: "Remote title", podcastTitle: "Remote show")

        sync.applyFavoriteChanges(changes, origin: .serverDelta)

        XCTAssertEqual(sync.favoriteSnapshot(guid: "remote-only")?.title, "Remote title")
        let list = FavoritesList.build(favoriteGuids: sync.favoriteEpisodeGuids, snapshots: sync.favoriteSnapshots,
                                       liveEpisodes: [], isDownloaded: { _ in false }, isHidden: { _ in false })
        XCTAssertEqual(list.stored.map(\.id), ["remote-only"])
    }

    /// This device's own star echoes back keyed by its audio URL (the server row has no
    /// GUID). Before this fix that echo was invisible; with fallback rows it would draw the
    /// same episode twice.
    func test_theURLKeyedEchoOfALocalStar_doesNotDuplicateIt() throws {
        let episode = makeSubscribedEpisode()
        podcastManager.toggleFavorite(episode: episode)
        sync.clearPendingFavoritePush(guid: episode.guid)   // the push was confirmed

        sync.applyFavoriteChanges(try recentRow(guid: nil, url: Self.audioUrl, favorited: true), origin: .serverDelta)

        XCTAssertEqual(sync.favoriteEpisodeGuids, [episode.guid], "the echo landed as a second star")
    }

    /// An unstar made on web names only the URL; it must clear the star this device
    /// keeps under the GUID.
    func test_aURLKeyedUnstar_clearsTheLocalStarItNames() throws {
        let episode = makeSubscribedEpisode()
        podcastManager.toggleFavorite(episode: episode)
        sync.clearPendingFavoritePush(guid: episode.guid)

        sync.applyFavoriteChanges(try recentRow(guid: nil, url: Self.audioUrl, favorited: false), origin: .serverDelta)

        XCTAssertFalse(sync.isFavorite(guid: episode.guid), "an unstar from another device never reached this star")
    }

    /// A URL-keyed star from another device for an episode this device has lands on the
    /// local GUID, so the episode's own row shows it starred.
    func test_aURLKeyedServerStarForALocalEpisode_landsOnItsGuid() throws {
        let episode = makeSubscribedEpisode()

        sync.applyFavoriteChanges(try recentRow(guid: nil, url: Self.audioUrl, favorited: true), origin: .serverDelta)

        XCTAssertEqual(sync.favoriteEpisodeGuids, [episode.guid])
    }

    /// Control: with no local episode to resolve to, the URL key is kept — the star still lands.
    func test_EDGE_aURLKeyedServerStarForAnUnknownEpisode_keepsItsURLKey() throws {
        sync.applyFavoriteChanges(try recentRow(guid: nil, url: "https://cdn.example.com/unknown.mp3", favorited: true),
                                  origin: .serverDelta)

        XCTAssertEqual(sync.favoriteEpisodeGuids, ["https://cdn.example.com/unknown.mp3"])
    }

    /// The pending-push guard still protects a local star from a stale URL-keyed echo.
    func test_aPendingLocalUnstar_survivesAURLKeyedStaleEcho() throws {
        try useYourPodsProfile()
        let episode = makeSubscribedEpisode()
        podcastManager.toggleFavorite(episode: episode)
        sync.clearPendingFavoritePush(guid: episode.guid)
        podcastManager.toggleFavorite(episode: episode)   // unstar; push left pending

        sync.applyFavoriteChanges(try recentRow(guid: nil, url: Self.audioUrl, favorited: true), origin: .serverDelta)

        XCTAssertFalse(sync.isFavorite(guid: episode.guid), "a stale echo re-starred what the user just unstarred")
    }
}

// MARK: - One audio file, two episodes

/// A URL-keyed server star must land on the RIGHT episode, or on none.
///
/// Two `Episode` rows can share an audio URL — a re-published or duplicated feed item, or
/// two shows syndicating one file. Resolving the URL to "whichever row the scan returns
/// first" stars (or unstars) a different episode than the one the user acted on. The row
/// carries its show's feed URL, so the lookup is scoped to it; with no show to scope by
/// and more than one candidate, nothing is mapped and the star stays URL-keyed — drawn as
/// a fallback row — which is recoverable, where starring the wrong episode is not.
final class FavoriteSharedAudioURLTests: FavoriteStoreTestCase {

    static let sharedAudio = "https://cdn.example.com/shared.mp3"
    static let feedA = "https://example.com/a.xml"
    static let feedB = "https://example.com/b.xml"

    /// Two subscribed shows, one episode each, both pointing at the same audio file.
    @discardableResult
    private func makeTwoShowsSharingOneFile() -> (a: Episode, b: Episode) {
        let showA = Podcast(url: Self.feedA, title: "Show A")
        let showB = Podcast(url: Self.feedB, title: "Show B")
        context.insert(showA)
        context.insert(showB)
        let a = Episode(guid: "a-guid", title: "Episode A", audioUrl: Self.sharedAudio)
        let b = Episode(guid: "b-guid", title: "Episode B", audioUrl: Self.sharedAudio)
        a.podcast = showA
        showA.episodes.append(a)
        context.insert(a)
        b.podcast = showB
        showB.episodes.append(b)
        context.insert(b)
        podcastManager.subscriptions = [showA, showB]
        return (a, b)
    }

    private func unstarEverything() {
        for key in sync.favoriteEpisodeGuids { sync.setFavorite(guid: key, favorited: false) }
    }

    /// Starred on this device, push confirmed — so a server delta is not held back.
    private func starLocally(_ episode: Episode) {
        if !sync.isFavorite(guid: episode.guid) { podcastManager.toggleFavorite(episode: episode) }
        sync.clearPendingFavoritePush(guid: episode.guid)
    }

    /// Both orderings, because an unscoped first-match lookup gets exactly one of them right.
    func test_aURLKeyedServerStar_landsOnTheEpisodeOfTheShowItNames() throws {
        makeTwoShowsSharingOneFile()
        for c in [(feed: Self.feedA, guid: "a-guid"), (feed: Self.feedB, guid: "b-guid")] {
            unstarEverything()

            sync.applyFavoriteChanges(try recentRow(guid: nil, url: Self.sharedAudio, favorited: true,
                                                    podcastUrl: c.feed), origin: .serverDelta)

            XCTAssertEqual(sync.favoriteEpisodeGuids, [c.guid], "a star from \(c.feed) landed on the wrong episode")
        }
    }

    func test_EDGE_aURLKeyedServerStar_withNoShow_andTwoCandidates_mapsToNeither() throws {
        makeTwoShowsSharingOneFile()

        sync.applyFavoriteChanges(try recentRow(guid: nil, url: Self.sharedAudio, favorited: true,
                                                podcastUrl: ""), origin: .serverDelta)

        XCTAssertFalse(sync.isFavorite(guid: "a-guid"), "an ambiguous URL was guessed onto episode A")
        XCTAssertFalse(sync.isFavorite(guid: "b-guid"), "an ambiguous URL was guessed onto episode B")
        XCTAssertEqual(sync.favoriteEpisodeGuids, [Self.sharedAudio], "the star must still land — under its URL")
    }

    /// Control: exactly one candidate still maps, whether or not the row names its show.
    func test_aSingleCandidate_stillMaps_withOrWithoutAShow() throws {
        let episode = makeSubscribedEpisode()
        for podcastUrl in [Self.feedUrl, ""] {
            unstarEverything()

            sync.applyFavoriteChanges(try recentRow(guid: nil, url: Self.audioUrl, favorited: true,
                                                    podcastUrl: podcastUrl), origin: .serverDelta)

            XCTAssertEqual(sync.favoriteEpisodeGuids, [episode.guid], "podcastUrl=\"\(podcastUrl)\"")
        }
    }

    /// The same rule for the in-memory step: two stars remembering one audio URL.
    func test_aURLKeyedUnstar_clearsOnlyTheStarOfTheShowItNames() throws {
        let (a, b) = makeTwoShowsSharingOneFile()
        for c in [(feed: Self.feedA, cleared: "a-guid", kept: "b-guid"),
                  (feed: Self.feedB, cleared: "b-guid", kept: "a-guid")] {
            starLocally(a)
            starLocally(b)

            sync.applyFavoriteChanges(try recentRow(guid: nil, url: Self.sharedAudio, favorited: false,
                                                    podcastUrl: c.feed), origin: .serverDelta)

            XCTAssertFalse(sync.isFavorite(guid: c.cleared), "an unstar from \(c.feed) did not clear its own star")
            XCTAssertTrue(sync.isFavorite(guid: c.kept), "an unstar from \(c.feed) cleared the other show's star")
        }
    }

    func test_EDGE_aURLKeyedUnstar_withNoShow_andTwoRememberingStars_clearsNeither() throws {
        let (a, b) = makeTwoShowsSharingOneFile()
        starLocally(a)
        starLocally(b)

        sync.applyFavoriteChanges(try recentRow(guid: nil, url: Self.sharedAudio, favorited: false,
                                                podcastUrl: ""), origin: .serverDelta)

        XCTAssertTrue(sync.isFavorite(guid: "a-guid"), "an ambiguous unstar was guessed onto episode A")
        XCTAssertTrue(sync.isFavorite(guid: "b-guid"), "an ambiguous unstar was guessed onto episode B")
    }
}

// MARK: - The list, built from the stars

final class FavoritesListTests: FavoriteStoreTestCase {

    func test_liveStarsDrawLiveRows_andTheRestDrawFromWhatTheyRemember() {
        let live = makeSubscribedEpisode(guid: "live")
        let list = FavoritesList.build(
            favoriteGuids: ["live", "gone", "bare"],
            snapshots: ["live": .init(title: "Live"), "gone": .init(title: "Gone episode", episodeUrl: "https://e/gone.mp3")],
            liveEpisodes: [live], isDownloaded: { _ in false }, isHidden: { _ in false })

        XCTAssertEqual(list.live.episodes.map(\.guid), ["live"])
        XCTAssertEqual(Set(list.stored.map(\.id)), ["gone", "bare"])
        XCTAssertNil(list.stored.first { $0.id == "bare" }?.title, "a star with nothing remembered draws a placeholder")
        XCTAssertFalse(list.isEmpty)
    }

    /// Hiding is respected in both halves of the list, as it is everywhere in the Library.
    func test_aHiddenStar_isNotListed() {
        let list = FavoritesList.build(favoriteGuids: ["hidden", "shown"],
                                       snapshots: ["hidden": .init(title: "H"), "shown": .init(title: "S")],
                                       liveEpisodes: [], isDownloaded: { _ in false }, isHidden: { $0 == "hidden" })

        XCTAssertEqual(list.stored.map(\.id), ["shown"])
    }

    /// A URL-keyed star whose URL is a live starred episode's audio is the same episode.
    func test_EDGE_aStoredStarForTheSameAudioAsALiveOne_isNotDrawnTwice() {
        let live = makeSubscribedEpisode(guid: "live")
        let list = FavoritesList.build(favoriteGuids: ["live", Self.audioUrl],
                                       snapshots: [Self.audioUrl: .init(episodeUrl: Self.audioUrl)],
                                       liveEpisodes: [live], isDownloaded: { _ in false }, isHidden: { _ in false })

        XCTAssertEqual(list.live.episodes.map(\.guid), ["live"])
        XCTAssertEqual(list.stored, [])
    }

    func test_storedRows_areNewestFirst_undatedLast_andFollowTheSearch() {
        let snapshots: [String: FavoriteEpisodeSnapshot] = [
            "old": .init(title: "Alpha story", pubDate: Date(timeIntervalSince1970: 100)),
            "new": .init(title: "Beta story", podcastTitle: "Alpha Show", pubDate: Date(timeIntervalSince1970: 900)),
            "undated": .init(title: "Gamma"),
        ]
        let all = FavoritesList.build(favoriteGuids: Set(snapshots.keys), snapshots: snapshots, liveEpisodes: [],
                                      isDownloaded: { _ in false }, isHidden: { _ in false })
        XCTAssertEqual(all.stored.map(\.id), ["new", "old", "undated"])

        let searched = FavoritesList.build(favoriteGuids: Set(snapshots.keys), snapshots: snapshots, liveEpisodes: [],
                                           titleQuery: "alpha", isDownloaded: { _ in false }, isHidden: { _ in false })
        XCTAssertEqual(searched.stored.map(\.id), ["new", "old"], "search matches the remembered episode or show title")
    }

    func test_EDGE_noStars_isEmpty() {
        let list = FavoritesList.build(favoriteGuids: [], snapshots: [:], liveEpisodes: [],
                                       isDownloaded: { _ in false }, isHidden: { _ in false })
        XCTAssertTrue(list.isEmpty)
    }
}

// MARK: - Invariants both platforms hold

final class FavoriteInvariantTests: FavoriteStoreTestCase {

    /// Starring and unstarring never touch hidden or played — independent axes.
    func test_starring_neverTouchesHiddenOrPlayed() async {
        for (played, hidden) in [(false, false), (true, false), (false, true), (true, true)] {
            Self.clearFavoriteDefaults()
            let episode = makeSubscribedEpisode(guid: "ep-\(played)-\(hidden)")
            episode.isPlayed = played
            if hidden {
                XCTAssertNoThrow(try context.save())
                let applied = await podcastManager.toggleHidden(episode: episode).value
                XCTAssertTrue(applied)
            }

            podcastManager.toggleFavorite(episode: episode)
            XCTAssertEqual(episode.isPlayed, played, "starring changed played (played=\(played), hidden=\(hidden))")
            XCTAssertEqual(sync.isHidden(guid: episode.guid), hidden, "starring changed hidden (played=\(played), hidden=\(hidden))")

            podcastManager.toggleFavorite(episode: episode)
            XCTAssertEqual(episode.isPlayed, played, "unstarring changed played (played=\(played), hidden=\(hidden))")
            XCTAssertEqual(sync.isHidden(guid: episode.guid), hidden, "unstarring changed hidden (played=\(played), hidden=\(hidden))")
        }
    }

    /// The Favorites list is not supposed to drain as the user listens — through the real
    /// mark-played path, not a bare property write.
    func test_markingPlayed_neverClearsAStar_orWhatItRemembers() {
        let episode = makeSubscribedEpisode()
        podcastManager.toggleFavorite(episode: episode)
        let remembered = sync.favoriteSnapshot(guid: episode.guid)

        podcastManager.markEpisodeAsPlayed(podcastUrl: Self.feedUrl, episodeGuid: episode.guid)

        XCTAssertTrue(episode.isPlayed, "precondition: the episode is now played")
        XCTAssertTrue(sync.isFavorite(guid: episode.guid), "marking played cleared the star")
        XCTAssertEqual(sync.favoriteSnapshot(guid: episode.guid), remembered, "marking played changed what the star remembers")
    }

    /// Nor does a completion arriving from another device.
    func test_aServerCompletion_neverClearsAStar() {
        let episode = makeSubscribedEpisode()
        podcastManager.toggleFavorite(episode: episode)

        sync.applyCompletedChanges([CompletedStateChange(guid: episode.guid)])

        XCTAssertTrue(sync.isFavorite(guid: episode.guid))
    }
}

// MARK: - Acting on a fallback row

final class StoredFavoriteActionTests: FavoriteStoreTestCase {

    private func starFromServer(key: String, url: String) throws {
        sync.applyFavoriteChanges(try recentRow(guid: key, url: url, favorited: true, title: "Remote"), origin: .serverDelta)
    }

    func test_unstarringAFallbackRow_removesTheStar_andQueuesThePush() throws {
        try useYourPodsProfile()
        try starFromServer(key: "remote", url: "https://cdn.example.com/r.mp3")

        podcastManager.unfavoriteStored(guid: "remote")

        XCTAssertFalse(sync.isFavorite(guid: "remote"))
        XCTAssertNil(sync.favoriteSnapshot(guid: "remote"))
        let pending = sync.pendingFavoritePushes()["remote"]
        XCTAssertEqual(pending?.episodeUrl, "https://cdn.example.com/r.mp3", "the unstar would never reach the server")
        XCTAssertEqual(pending?.favorited, false)
    }

    /// Streams the remembered URL through the ordinary play path — no local file, so
    /// nothing is downloaded first.
    func test_aFallbackRowPlays_theRememberedAudioURL() throws {
        let snapshot = FavoriteEpisodeSnapshot(title: "T", podcastTitle: "P", podcastUrl: Self.feedUrl,
                                               artworkUrl: "https://a", episodeUrl: "https://cdn.example.com/r.mp3",
                                               pubDate: Self.pubDate, durationSeconds: 61)

        let item = try XCTUnwrap(snapshot.queueItem(id: "remote"))

        XCTAssertEqual(item.id, "remote")
        XCTAssertEqual(item.audioUrl, "https://cdn.example.com/r.mp3")
        XCTAssertEqual(item.title, "T")
        XCTAssertEqual(item.podcastTitle, "P")
        XCTAssertEqual(item.podcastUrl, Self.feedUrl)
        XCTAssertEqual(item.durationSeconds, 61)
        XCTAssertNil(item.localFileUrl)
    }

    func test_EDGE_aFallbackRowWithNoURL_isNotPlayable_butHasATitle() {
        XCTAssertNil(FavoriteEpisodeSnapshot(title: "T").queueItem(id: "x"))
        let untitled = FavoriteEpisodeSnapshot(episodeUrl: "https://cdn.example.com/u.mp3").queueItem(id: "u")
        XCTAssertFalse(untitled?.title.isEmpty ?? true, "a placeholder title, not an empty Now Playing")
    }

    /// CarPlay's star on a playing fallback favorite (no Episode row) must still work.
    func test_starringThePlayingItemWithNoEpisode_starsAndUnstars() throws {
        let item = try XCTUnwrap(FavoriteEpisodeSnapshot(title: "T", podcastUrl: Self.feedUrl,
                                                         episodeUrl: "https://cdn.example.com/q.mp3").queueItem(id: "q"))

        podcastManager.toggleFavorite(queueItem: item)
        XCTAssertTrue(sync.isFavorite(guid: "q"))
        XCTAssertEqual(sync.favoriteSnapshot(guid: "q")?.episodeUrl, "https://cdn.example.com/q.mp3")

        podcastManager.toggleFavorite(queueItem: item)
        XCTAssertFalse(sync.isFavorite(guid: "q"))
    }
}

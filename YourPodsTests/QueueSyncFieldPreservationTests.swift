import SwiftData
import XCTest
@testable import YourPods

/// A Pro queue-sync rebuild must not drop the per-item fields the server
/// row cannot carry.
///
/// `QueueSyncItem` (the wire row) has nowhere to put `privacyMode`, chapters,
/// transcript, skip/speed or the artwork fallback, so every path that builds a
/// fresh `QueueItem` out of a server row starts those fields at their defaults.
/// Skip/speed are re-resolved at play time (`AudioManager.playEpisode` →
/// `settingsResolver`), but `privacyMode` is **not** — `AudioManager` reads
/// `item.privacyMode` directly before stripping tracking prefixes — and nothing
/// re-resolves chapters or the transcript snapshot either.
///
/// Queue sync is Pro-only (`YourPodsProClient.supportsQueueSync == true`;
/// `GPodderClient` returns false and Vault has no client at all), so these are
/// the only two entry points that can reach the rebuilds.
///
/// Table-driven over every rebuild site — the project's "parameterize, don't
/// copy-paste" rule; seven near-identical sites × nine fields is exactly the
/// shape that balloons into sixty copy-pasted methods.
@MainActor
final class QueueSyncFieldPreservationTests: XCTestCase {

    // MARK: - Sentinels

    private static let feedUrl = "https://example.com/feed.xml"
    nonisolated private static let chaptersUrl = "https://example.com/chapters.json"
    nonisolated private static let chaptersJSON = #"[{"startTime":0,"title":"Intro"}]"#
    nonisolated private static let transcriptUrl = "https://example.com/transcript.vtt"
    nonisolated private static let transcriptType = "text/vtt"
    nonisolated private static let logoUrl = "https://example.com/logo.png"
    nonisolated private static let episodeDescription = "A description the chapter fallback parses."
    nonisolated private static let author = "Sentinel Author"

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var settingsManager: SettingsManager!

    private let testProfileId = "test-profile-queue-field-preservation"

    /// These live under non-namespaced global `UserDefaults` keys shared with
    /// every other test file — snapshot and restore them so this class can't
    /// leak settings into whatever runs next in the same process.
    private var savedP3: Bool = false
    private var savedSkipIntro: Int = 0
    private var savedSkipOutro: Int = 0
    private var savedSpeed: Double = 1.0
    private var savedStrategy: SyncStrategy = .ask
    private var savedProfileId: String?

    override func setUp() async throws {
        try await super.setUp()
        let sm = SettingsManager()
        savedP3 = sm.p3Enabled
        savedSkipIntro = sm.skipIntroSeconds
        savedSkipOutro = sm.skipOutroSeconds
        savedSpeed = sm.playbackSpeed
        savedStrategy = sm.syncConflictStrategy
        savedProfileId = UserDefaults.standard.string(forKey: "activeProfileId")
    }

    override func tearDown() async throws {
        let sm = SettingsManager()
        sm.p3Enabled = savedP3
        sm.skipIntroSeconds = savedSkipIntro
        sm.skipOutroSeconds = savedSkipOutro
        sm.playbackSpeed = savedSpeed
        sm.syncConflictStrategy = savedStrategy
        if let savedProfileId {
            UserDefaults.standard.set(savedProfileId, forKey: "activeProfileId")
        } else {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
        }
        clearQueueSyncDefaults()
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        settingsManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearQueueSyncDefaults() {
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition",
                    "proQueueSyncCompleted", "proQueueSyncServerGuids", "proQueueVersion",
                    "subscriptionUrls_\(testProfileId)"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - The rebuild sites

    /// Every place a queue sync can produce a `QueueItem`, identified by the
    /// enclosing function and the step within it.
    ///
    /// Deliberately no line numbers. These strings are what a failure message
    /// prints, and the numbers drifted twice during this one piece of work — the sites
    /// moved once when the merge helper landed and again when the fresh-device
    /// path was routed through it, so every anchor written down was stale by the
    /// time anyone read it. The function plus the step is the durable identifier
    /// and is enough to find the code.
    private enum Site: String, CaseIterable {
        case reconcilePosition =
            "syncQueueWithServer — Step 2a position reconcile"
        case adoptServerOnlyMetadata =
            "syncQueueWithServer — Step 4 adopt, no local episode"
        case mergeServerNewWithLocalEpisode =
            "syncQueueWithServer — Step 2b server-new + local episode"
        case adoptWithLocalEpisode =
            "syncQueueWithServer — Step 4 adopt + local episode"
        case mergeServerNewWithoutLocalEpisode =
            "syncQueueWithServer — Step 2b server-new, unsubscribed podcast, no local episode"
        case pullWithLocalEpisode =
            "pullQueueFromProServer — local episode branch"
        case pullWithoutLocalEpisode =
            "pullQueueFromProServer — server metadata branch"
        case resolveQueueConflict =
            "resolveQueueConflict — chosen-position rebuild"
        /// Not "a fresh install" — `isFreshDevice` is
        /// `localItems.isEmpty && currentId == nil`, i.e. an empty Up Next with
        /// nothing loaded, which any user reaches by finishing their queue.
        case freshDeviceAdopt =
            "syncQueueWithServer — fresh-device adopt via buildQueueItemFromSyncItem"
        /// Subscribed podcast, episode row not fetched here yet — the
        /// case the no-twin settings resolution exists for.
        case mergeServerNewSubscribedNoEpisode =
            "syncQueueWithServer — Step 2b server-new, subscribed podcast but no local episode"
        /// The half of the same review point that is a deliberate widening: the author/artwork
        /// chains now run for the twin branch too, so a twin that never had them
        /// resolved picks them up from the podcast row.
        case adoptTwinMissingPodcastFields =
            "syncQueueWithServer — Step 4 adopt, twin with no author/logo + subscribed podcast"
    }

    private struct Expected {
        var positionSeconds: Int
        var privacyMode: Bool
        var skipIntroSeconds: Int
        var skipOutroSeconds: Int
        var playbackSpeed: Float
        var chaptersUrl: String?
        var chaptersJSON: String?
        var transcriptUrl: String?
        var transcriptType: String?
        var fallbackArtworkUrl: String?
        var episodeDescription: String?
        var podcastAuthor: String?

        /// Everything the local twin (or the local `Episode`) carried.
        static func sentinels(position: Int) -> Expected {
            Expected(
                positionSeconds: position,
                privacyMode: true,
                skipIntroSeconds: 11,
                skipOutroSeconds: 22,
                playbackSpeed: 1.75,
                chaptersUrl: QueueSyncFieldPreservationTests.chaptersUrl,
                chaptersJSON: QueueSyncFieldPreservationTests.chaptersJSON,
                transcriptUrl: QueueSyncFieldPreservationTests.transcriptUrl,
                transcriptType: QueueSyncFieldPreservationTests.transcriptType,
                fallbackArtworkUrl: QueueSyncFieldPreservationTests.logoUrl,
                episodeDescription: QueueSyncFieldPreservationTests.episodeDescription,
                podcastAuthor: QueueSyncFieldPreservationTests.author
            )
        }

        /// An episode from a podcast this device is **not** subscribed to and has
        /// never fetched: nothing local to preserve and no podcast row to read,
        /// so the settings-derived fields fall back to the global defaults and
        /// everything feed-derived stays nil. (A review asked which of the two
        /// no-episode shapes this case is — it is the unsubscribed one, so the
        /// nil `fallbackArtworkUrl`/`podcastAuthor` expectations stand.)
        ///
        /// Speed behaves like the others again. It was carved out as an exception
        /// in an earlier 26.9.0 build, which retired the global speed tier outright;
        /// a later build restored it as a *default* after that reset every unset
        /// show to 1.0×. So an unknown
        /// podcast now inherits the user's default speed exactly as it inherits
        /// skip-intro and privacyMode. The scenario sets a distinctive 1.25× on
        /// purpose: it is what makes this assertion prove the default is actually
        /// applied rather than the field merely happening to be 1.0×.
        static func globalsOnly(position: Int) -> Expected {
            Expected(
                positionSeconds: position,
                privacyMode: true,
                skipIntroSeconds: 7,
                skipOutroSeconds: 0,
                playbackSpeed: 1.25,
                chaptersUrl: nil,
                chaptersJSON: nil,
                transcriptUrl: nil,
                transcriptType: nil,
                fallbackArtworkUrl: nil,
                episodeDescription: nil,
                podcastAuthor: nil
            )
        }

        /// A twin carrying everything except an author and a logo — the shape an
        /// entry built by an older sync has.
        ///
        /// The expected *values* are `sentinels` exactly, and that is the point:
        /// the twin supplies everything but those two fields, the subscribed
        /// podcast row supplies those two, and the entry must end up
        /// indistinguishable from one whose twin had them all along. Named
        /// separately so the case reads by intent — the provenance differs even
        /// though the result does not.
        static func twinWithoutPodcastFields(position: Int) -> Expected {
            sentinels(position: position)
        }

        /// Subscribed podcast, but this device has not fetched the episode row.
        /// Per-podcast settings apply, and the podcast's own author and logo are
        /// in hand — so they must be used, even though there is no `Episode`.
        static func subscribedButNoEpisode(position: Int) -> Expected {
            Expected(
                positionSeconds: position,
                privacyMode: true,
                skipIntroSeconds: 11,
                skipOutroSeconds: 22,
                playbackSpeed: 1.75,
                chaptersUrl: nil,
                chaptersJSON: nil,
                transcriptUrl: nil,
                transcriptType: nil,
                fallbackArtworkUrl: QueueSyncFieldPreservationTests.logoUrl,
                episodeDescription: nil,
                podcastAuthor: QueueSyncFieldPreservationTests.author
            )
        }
    }

    // MARK: - The test

    func test_queueSyncRebuilds_preservePerItemLocalFields() async throws {
        for site in Site.allCases {
            let (rebuilt, expected) = try await run(site)
            assertPreserved(rebuilt, expected, site: site)
        }
    }

    // MARK: - A clip row keeps its clip

    /// A clip row is keyed by its clip id, not by the episode's guid. A local clip row
    /// and the server's copy of it are one row through Step 2a/2b (merge) and Step 4 (adopt): the clip survives,
    /// from the server's copy when the response carries it and from the local twin when it does not, and the
    /// twin's per-item fields are still found.
    func test_aClipRow_keepsItsClip_throughMergeAndAdopt() async throws {
        let clipId = "ultra-topic:3f1c0a52-0000-4000-8000-000000000001"
        let parts = [QueueClipPart(startSec: 110, endSec: 420), QueueClipPart(startSec: 1800, endSec: 2100)]
        let audioUrl = "https://example.com/ep-clip-src.mp3"
        let localClip = try XCTUnwrap(QueueClip(id: clipId, title: "Local title", startSec: 110, endSec: 2100,
                                                parts: parts, episodeGuid: "ep-clip-src"))
        let serverClip = QueueSyncClip(id: clipId, title: "Server title", startSec: 110, endSec: 2100, parts: parts)

        // (name, does the adopt response carry the clip, expected clip title)
        let cases: [(String, Bool, String)] = [
            ("the response carries the clip", true, "Server title"),
            ("the response is a pre-clip echo (guid = clip id, no clip)", false, "Local title"),
        ]
        for c in cases {
            try await makeWorld()
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            let pulled = QueueSyncItem(
                podcastUrl: Self.feedUrl, episodeUrl: audioUrl, episodeGuid: "ep-clip-src",
                sortOrder: 1, positionSec: 0, title: "Server ep-clip-src", podcastTitle: "Podcast", clip: serverClip)
            let echoed = c.1 ? pulled : QueueSyncItem(
                podcastUrl: Self.feedUrl, episodeUrl: audioUrl, episodeGuid: clipId,
                sortOrder: 1, positionSec: 0, title: "Server ep-clip-src", podcastTitle: "Podcast")
            await spy.setServerQueue([pulled])
            await spy.setSyncResponse([echoed])
            playerManager.setSyncClient(spy, deviceId: "test-device")

            let twin = QueueItem(
                id: clipId, title: "Local ep-clip-src", podcastTitle: "Podcast", audioUrl: audioUrl,
                artworkUrl: nil, durationSeconds: 3600, podcastUrl: Self.feedUrl, pubDate: nil,
                skipIntroSeconds: 11, skipOutroSeconds: 22, playbackSpeed: 1.75, privacyMode: true,
                queueClip: localClip)
            audioManager.replaceQueue([filler(id: "ep-filler-clip"), twin])

            _ = await playerManager.syncQueueWithServer()

            let rows = audioManager.queue.filter { $0.id == clipId }
            XCTAssertEqual(rows.count, 1, "\(c.0): the clip row is one row")
            XCTAssertFalse(audioManager.queue.contains { $0.id == "ep-clip-src" },
                           "\(c.0): the server's copy is not mistaken for the episode's own row")
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(row.queueClip?.id, clipId, c.0)
            XCTAssertEqual(row.queueClip?.title, c.2, c.0)
            XCTAssertEqual(row.queueClip?.parts, parts, "\(c.0): the topic's parts survive")
            XCTAssertEqual(row.queueClip?.episodeGuid, "ep-clip-src", c.0)
            XCTAssertTrue(row.privacyMode, "\(c.0): the twin is matched by row key, so its per-item fields survive")
            XCTAssertEqual(row.playbackSpeed, 1.75, c.0)
        }
    }

    // MARK: - Scenario runner

    // MARK: - Feed-scoped episode lookup

    /// Two followed shows can share an item guid. A server row names its feed, so it is rebuilt from that feed's
    /// Episode, never the other's: table-driven over both feeds, so one row fails whichever order they are listed in.
    func test_serverRow_isRebuiltFromItsOwnFeedsEpisode_whenAnotherFeedSharesTheGuid() async throws {
        let feedA = "https://a.example.test/feed.xml", feedB = "https://b.example.test/feed.xml"
        for target in [feedA, feedB] {
            try await makeWorld()
            for (feed, show) in [(feedA, "Show A"), (feedB, "Show B")] {
                let podcast = Podcast(url: feed, title: show)
                context.insert(podcast)
                context.insert(Episode(guid: "1", title: "\(show) episode", audioUrl: "\(feed)/1.mp3",
                                       durationSeconds: 1800, podcast: podcast))
            }
            try context.save()
            podcastManager.loadSubscriptions()
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([QueueSyncItem(podcastUrl: target, episodeUrl: "\(target)/1.mp3", episodeGuid: "1",
                                                    sortOrder: 1, positionSec: 0, title: "Server", podcastTitle: "Server")])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue([filler(id: "ep-filler-feeds")])   // not a fresh device: Step 2b and Step 4 rebuild

            _ = await playerManager.syncQueueWithServer()

            let row = try XCTUnwrap(audioManager.queue.first { $0.id == "1" }, target)
            XCTAssertEqual(row.audioUrl, "\(target)/1.mp3", "\(target): rebuilt from the other feed's Episode")
            playerManager.cancelInFlightPlaybackSync()
        }
    }

    /// The feed-scoped lookup must not let a played episode back into Up Next because the server row spells the feed
    /// differently (http/https, a trailing slash, a moved feed) or carries no guid. A guid-only match is used only when
    /// exactly one followed show holds that guid, so another show's played copy never hides an unplayed row.
    func test_aPlayedEpisode_staysOutOfUpNext_whenTheRowsFeedSpellingDiffersOrItHasNoGuid() async throws {
        let feedA = "https://a.example.test/feed.xml", feedB = "https://b.example.test/feed.xml"
        struct Row { let name: String; let podcastUrl: String; let guid: String?; let episodeUrl: String; let expectedInUpNext: Bool }
        let rows = [
            Row(name: "the row spells the feed http://", podcastUrl: "http://a.example.test/feed.xml", guid: "played-1",
                episodeUrl: "\(feedA)/played-1.mp3", expectedInUpNext: false),
            Row(name: "the row has no guid", podcastUrl: feedA, guid: nil,
                episodeUrl: "\(feedA)/played-2.mp3", expectedInUpNext: false),
            Row(name: "control: two shows share the guid, so another show's played copy hides nothing",
                podcastUrl: "\(feedB)/", guid: "shared", episodeUrl: "\(feedB)/shared.mp3", expectedInUpNext: true),
        ]
        for row in rows {
            try await makeWorld()
            let showA = Podcast(url: feedA, title: "Show A"), showB = Podcast(url: feedB, title: "Show B")
            context.insert(showA); context.insert(showB)
            for (guid, show, feed, played) in [("played-1", showA, feedA, true), ("played-2", showA, feedA, true),
                                               ("shared", showA, feedA, true), ("shared", showB, feedB, false)] {
                let episode = Episode(guid: guid, title: "\(show.title) \(guid)", audioUrl: "\(feed)/\(guid).mp3",
                                      durationSeconds: 1800, podcast: show)
                context.insert(episode)
                if played { episode.markPlayedIfNeeded() }
            }
            try context.save()
            podcastManager.loadSubscriptions()
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([QueueSyncItem(podcastUrl: row.podcastUrl, episodeUrl: row.episodeUrl,
                                                    episodeGuid: row.guid, sortOrder: 1, positionSec: 0,
                                                    title: "Server", podcastTitle: "Server")])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue([filler(id: "ep-filler-played")])   // not a fresh device: Step 2b filters

            _ = await playerManager.syncQueueWithServer()

            let inUpNext = audioManager.queue.contains { $0.audioUrl == row.episodeUrl || $0.id == (row.guid ?? row.episodeUrl) }
            XCTAssertEqual(inUpNext, row.expectedInUpNext, row.name)
            playerManager.cancelInFlightPlaybackSync()
        }
    }

    private func run(_ site: Site) async throws -> (QueueItem?, Expected) {
        try await makeWorld()

        switch site {
        case .reconcilePosition:
            // Shared item, server moved the position on. No local Episode, so
            // the ADOPT step takes its server-metadata branch.
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([serverRow(id: "ep-recon", position: 500)])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue([localTwin(id: "ep-recon", position: 100)])

            _ = await playerManager.syncQueueWithServer()
            return (audioManager.queue.first { $0.id == "ep-recon" }, .sentinels(position: 500))

        case .adoptServerOnlyMetadata:
            // Same shape, but the positions already agree, so Step 2a takes its
            // "unchanged" branch and only the ADOPT rebuild runs.
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([serverRow(id: "ep-adopt-bare", position: 500)])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue([localTwin(id: "ep-adopt-bare", position: 500)])

            _ = await playerManager.syncQueueWithServer()
            return (audioManager.queue.first { $0.id == "ep-adopt-bare" }, .sentinels(position: 500))

        case .mergeServerNewWithLocalEpisode:
            // Server row this device does not have queued, but whose Episode is
            // in the local library — Step 2b's rich branch, then ADOPT's.
            insertEpisode(guid: "ep-new-known", podcastSettings: sentinelPodcastSettings())
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([serverRow(id: "ep-new-known", position: 300)])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue([filler(id: "ep-filler-1")])

            _ = await playerManager.syncQueueWithServer()
            return (audioManager.queue.first { $0.id == "ep-new-known" }, .sentinels(position: 300))

        case .adoptWithLocalEpisode:
            // Already queued AND in the local library, positions agree — only
            // ADOPT's local-episode branch rebuilds it. The podcast carries no
            // settings of its own and the global P3 switch is off, so a passing
            // `privacyMode` can only have come from the local twin.
            insertEpisode(guid: "ep-shared-known", podcastSettings: PodcastSettings())
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([serverRow(id: "ep-shared-known", position: 400)])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue([localTwin(id: "ep-shared-known", position: 400)])

            _ = await playerManager.syncQueueWithServer()
            return (audioManager.queue.first { $0.id == "ep-shared-known" }, .sentinels(position: 400))

        case .mergeServerNewWithoutLocalEpisode:
            // Server row for an episode this device has never seen: no twin, no
            // Episode. Nothing to preserve — but the item must still pick up the
            // user's global playback settings rather than silently defaulting.
            // Speed included: it is set to a distinctive 1.25× so the expectation
            // proves the default was applied and not merely defaulted to 1.0×.
            settingsManager.p3Enabled = true
            settingsManager.skipIntroSeconds = 7
            settingsManager.playbackSpeed = 1.25
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([serverRow(id: "ep-new-unknown", position: 300)])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue([filler(id: "ep-filler-2")])

            _ = await playerManager.syncQueueWithServer()
            return (audioManager.queue.first { $0.id == "ep-new-unknown" }, .globalsOnly(position: 300))

        case .pullWithLocalEpisode:
            insertEpisode(guid: "ep-pull-known", podcastSettings: PodcastSettings())
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([serverRow(id: "ep-pull-known", position: 400)])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue([localTwin(id: "ep-pull-known", position: 100)])

            await playerManager.pullQueueFromProServer()
            return (audioManager.queue.first { $0.id == "ep-pull-known" }, .sentinels(position: 400))

        case .pullWithoutLocalEpisode:
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([serverRow(id: "ep-pull-bare", position: 400)])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue([localTwin(id: "ep-pull-bare", position: 100)])

            await playerManager.pullQueueFromProServer()
            return (audioManager.queue.first { $0.id == "ep-pull-bare" }, .sentinels(position: 400))

        case .resolveQueueConflict:
            audioManager.replaceQueue([localTwin(id: "ep-conflict", position: 100)])
            let conflict = SyncConflict(
                episodeGuid: "ep-conflict",
                episodeTitle: "Local ep-conflict",
                podcastTitle: "Podcast",
                podcastUrl: Self.feedUrl,
                artworkUrl: nil,
                audioUrl: "https://example.com/ep-conflict.mp3",
                localPosition: 100,
                serverPosition: 500,
                serverTimestamp: 0,
                totalDuration: 3600,
                occurrenceCount: 1
            )
            playerManager.resolveQueueConflict(conflict, chosenPosition: 500)
            return (audioManager.queue.first { $0.id == "ep-conflict" }, .sentinels(position: 500))

        case .freshDeviceAdopt:
            // Empty Up Next + nothing loaded = `isFreshDevice`, so the whole
            // merge/push/adopt run is skipped and the queue is built purely by
            // buildQueueItemFromSyncItem. The Episode IS in the local library —
            // the path looks it up already — so everything it carries must land
            // on the queue entry, not just the skip/speed/privacy settings.
            insertEpisode(guid: "ep-fresh", podcastSettings: sentinelPodcastSettings())
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([serverRow(id: "ep-fresh", position: 250)])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            XCTAssertTrue(audioManager.queue.isEmpty, "precondition: fresh-device gate needs an empty queue")
            XCTAssertNil(audioManager.currentItem, "precondition: fresh-device gate needs no current item")

            _ = await playerManager.syncQueueWithServer()
            return (audioManager.queue.first { $0.id == "ep-fresh" }, .sentinels(position: 250))

        case .mergeServerNewSubscribedNoEpisode:
            // Subscribed podcast, episode row absent. The helper resolves the
            // podcast by feed URL for settings — so its author and logo are in
            // hand and must be used too.
            insertPodcastOnly(settings: sentinelPodcastSettings())
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([serverRow(id: "ep-sub-no-episode", position: 300)])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue([filler(id: "ep-filler-3")])

            _ = await playerManager.syncQueueWithServer()
            return (audioManager.queue.first { $0.id == "ep-sub-no-episode" },
                    .subscribedButNoEpisode(position: 300))

        case .adoptTwinMissingPodcastFields:
            // Twin present but with no author and no artwork fallback, and the
            // podcast subscribed with NO settings of its own while the global P3
            // switch is off. So privacyMode/skip/speed can only have come from
            // the twin (precedence still pinned), and the author/logo can only
            // have come from the podcast row (the widening).
            insertPodcastOnly(settings: PodcastSettings())
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([serverRow(id: "ep-twin-bare", position: 500)])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue([localTwin(id: "ep-twin-bare", position: 500, podcastFields: false)])

            _ = await playerManager.syncQueueWithServer()
            return (audioManager.queue.first { $0.id == "ep-twin-bare" },
                    .twinWithoutPodcastFields(position: 500))
        }
    }

    // MARK: - Assertions

    private func assertPreserved(_ item: QueueItem?, _ expected: Expected, site: Site) {
        guard let item else {
            XCTFail("\(site.rawValue): the episode is missing from the queue entirely after the sync")
            return
        }

        XCTAssertEqual(item.positionSeconds, expected.positionSeconds,
                       "\(site.rawValue): the rebuild must still take the new position")

        XCTAssertEqual(item.privacyMode, expected.privacyMode,
                       """
                       \(site.rawValue): a queue-sync rebuild dropped privacyMode. \
                       AudioManager reads item.privacyMode directly at play time and never \
                       re-resolves it, so P3 tracking-URL stripping silently switches off for \
                       this episode after a routine sync.
                       """)

        XCTAssertEqual(item.chaptersUrl, expected.chaptersUrl,
                       "\(site.rawValue): a queue-sync rebuild dropped chaptersUrl — the episode's feed chapters vanish")
        XCTAssertEqual(item.chaptersJSON, expected.chaptersJSON,
                       "\(site.rawValue): a queue-sync rebuild dropped chaptersJSON — inline Podlove chapters vanish")
        XCTAssertEqual(item.episodeDescription, expected.episodeDescription,
                       "\(site.rawValue): a queue-sync rebuild dropped episodeDescription — the description chapter fallback has nothing to parse")

        XCTAssertEqual(item.transcriptUrl, expected.transcriptUrl,
                       "\(site.rawValue): a queue-sync rebuild dropped transcriptUrl")
        XCTAssertEqual(item.transcriptType, expected.transcriptType,
                       "\(site.rawValue): a queue-sync rebuild dropped transcriptType")

        XCTAssertEqual(item.fallbackArtworkUrl, expected.fallbackArtworkUrl,
                       "\(site.rawValue): a queue-sync rebuild dropped fallbackArtworkUrl — Now Playing loses its podcast-logo artwork fallback")
        XCTAssertEqual(item.podcastAuthor, expected.podcastAuthor,
                       "\(site.rawValue): a queue-sync rebuild dropped podcastAuthor, which the local library still knows")

        XCTAssertEqual(item.skipIntroSeconds, expected.skipIntroSeconds,
                       "\(site.rawValue): a queue-sync rebuild dropped skipIntroSeconds")
        XCTAssertEqual(item.skipOutroSeconds, expected.skipOutroSeconds,
                       "\(site.rawValue): a queue-sync rebuild dropped skipOutroSeconds")
        XCTAssertEqual(item.playbackSpeed, expected.playbackSpeed,
                       "\(site.rawValue): a queue-sync rebuild dropped playbackSpeed")
    }

    // MARK: - World building

    private func makeWorld() async throws {
        clearQueueSyncDefaults()
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext

        podcastManager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager

        settingsManager = SettingsManager()
        settingsManager.syncConflictStrategy = .serverWins
        settingsManager.p3Enabled = false
        settingsManager.skipIntroSeconds = 0
        settingsManager.skipOutroSeconds = 0
        settingsManager.playbackSpeed = 1.0
        playerManager.settingsManager = settingsManager
        podcastManager.settingsManager = settingsManager
    }

    private func sentinelPodcastSettings() -> PodcastSettings {
        var settings = PodcastSettings()
        settings.skipIntroSeconds = 11
        settings.skipOutroSeconds = 22
        settings.playbackSpeed = 1.75
        settings.privacyMode = true
        return settings
    }

    /// A subscribed podcast with no episode rows fetched yet — the shape a
    /// server queue row hits when the show is in the library but its episode
    /// list has not been pulled on this device.
    @discardableResult
    private func insertPodcastOnly(settings: PodcastSettings) -> Podcast {
        let podcast = Podcast(url: Self.feedUrl, title: "Podcast", logoUrl: Self.logoUrl, author: Self.author)
        podcast.settings = settings
        context.insert(podcast)
        try! context.save()
        podcastManager.loadSubscriptions()
        return podcast
    }

    private func insertEpisode(guid: String, podcastSettings: PodcastSettings) {
        let podcast = Podcast(url: Self.feedUrl, title: "Podcast", logoUrl: Self.logoUrl, author: Self.author)
        podcast.settings = podcastSettings
        context.insert(podcast)

        let episode = Episode(
            guid: guid,
            title: "Local \(guid)",
            episodeDescription: Self.episodeDescription,
            audioUrl: "https://example.com/\(guid).mp3",
            pubDate: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 3600,
            chaptersUrl: Self.chaptersUrl,
            transcriptUrl: Self.transcriptUrl,
            transcriptType: Self.transcriptType,
            podcast: podcast
        )
        episode.chaptersJSON = Self.chaptersJSON
        context.insert(episode)

        try! context.save()
        podcastManager.loadSubscriptions()
    }

    /// A local queue entry carrying every field a server row cannot express.
    /// `podcastFields: false` drops the author and the artwork fallback, which is
    /// what an entry built by a pre-fix sync looks like.
    private func localTwin(id: String, position: Int, podcastFields: Bool = true) -> QueueItem {
        QueueItem(
            id: id,
            title: "Local \(id)",
            podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: position,
            podcastUrl: Self.feedUrl,
            pubDate: Date(timeIntervalSince1970: 1_700_000_000),
            podcastAuthor: podcastFields ? Self.author : nil,
            chaptersUrl: Self.chaptersUrl,
            transcriptUrl: Self.transcriptUrl,
            transcriptType: Self.transcriptType,
            episodeDescription: Self.episodeDescription,
            chaptersJSON: Self.chaptersJSON,
            skipIntroSeconds: 11,
            skipOutroSeconds: 22,
            playbackSpeed: 1.75,
            privacyMode: true,
            fallbackArtworkUrl: podcastFields ? Self.logoUrl : nil
        )
    }

    /// A plain local entry, present only so the sync isn't treated as a fresh
    /// device (which adopts the server queue wholesale and skips the merge).
    private func filler(id: String) -> QueueItem {
        QueueItem(
            id: id,
            title: "Filler \(id)",
            podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: Self.feedUrl,
            pubDate: nil
        )
    }

    private func serverRow(id: String, position: Double) -> QueueSyncItem {
        QueueSyncItem(
            podcastUrl: Self.feedUrl,
            episodeUrl: "https://example.com/\(id).mp3",
            episodeGuid: id,
            sortOrder: 1,
            positionSec: position,
            title: "Server \(id)",
            podcastTitle: "Podcast",
            artworkUrl: nil,
            durationSec: 3600
        )
    }
}

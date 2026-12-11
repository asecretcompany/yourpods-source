import SwiftData
import XCTest
@testable import YourPods

/// A `/playback/recent` row seeds a CAS baseline, so the first push of an episode this
/// device only ever read stops carrying `baseVersion: 0` (which files a conflict the web's sheet prompts on).
///
/// `PlaybackBaselineStore` records an agreement only on an ack or an adopt. A pulled row therefore seeds a
/// baseline only where this device now agrees with it: seeding a row the device did not take would let its
/// next push land verbatim over another device's newer value, with no `.ask` prompt.
///
/// Three halves. The parse half pins that each row's `version` survives the decode, on the server's own
/// captured response. The seeding half drives `seedPlaybackBaselines` against a real in-memory library. The
/// scenario half walks a relisten elsewhere through the apply and the seed, because a stale
/// `syncedCompleted: true` is what would keep the now-playing gate shut.
@MainActor
final class RecentRowBaselineTests: XCTestCase {

    // `nonisolated`: the spec structs below take them as default values.
    private nonisolated static let feedUrl = "https://example.com/feed.xml"

    private nonisolated static func audioUrl(_ guid: String) -> String { "https://example.com/\(guid).mp3" }

    // MARK: - Parse half

    func test_parseRecentResponse_carriesEachRowsVersion_fromTheServerFixture() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/playback-recent-response.json")

        let parsed = try YourPodsProClient.parseRecentResponse(try Data(contentsOf: url))

        XCTAssertEqual(parsed.versions, [
            PulledPlaybackVersion(episodeUrl: "https://cdn.example.com/ep1.mp3", episodeGuid: "guid-ep1",
                                  version: 4, completed: true, positionSec: 1234.5),
            PulledPlaybackVersion(episodeUrl: "https://cdn.example.com/ep2.mp3", episodeGuid: "guid-ep2",
                                  version: 1, completed: false, positionSec: 0),
            PulledPlaybackVersion(episodeUrl: "https://cdn.example.com/ep3.mp3", episodeGuid: "guid-ep3",
                                  version: 12, completed: false, positionSec: 600),
        ])
    }

    func test_EDGE_aRowWithNoVersion_carriesNone() throws {
        // Row 1 has no `version` (a server predating it). Row 2 has one but no `completed`: absent is not `false`, and an
        // entry that said "unfinished" would seed a baseline over a row that said nothing about it. Row 3 has both.
        let json = Data("""
        {"states": [
          {"podcastUrl": "f", "episodeUrl": "https://x/1.mp3", "episodeGuid": "g1", "positionSec": 10},
          {"podcastUrl": "f", "episodeUrl": "https://x/2.mp3", "positionSec": 20, "version": 3},
          {"podcastUrl": "f", "episodeUrl": "https://x/3.mp3", "positionSec": 30, "version": 5, "completed": true}
        ]}
        """.utf8)

        let parsed = try YourPodsProClient.parseRecentResponse(json)

        XCTAssertEqual(parsed.versions, [
            PulledPlaybackVersion(episodeUrl: "https://x/3.mp3", episodeGuid: nil, version: 5,
                                  completed: true, positionSec: 30),
        ], "a row with no version, or no completed, carries none")
    }

    // MARK: - World

    /// One library episode. `feed` files it under that subscription (subscriptions are in first-use order).
    private struct EpisodeSpec {
        let guid: String
        var played = false
        var listened = 600
        var feed = RecentRowBaselineTests.feedUrl
        var audio: String?
        var url: String { audio ?? RecentRowBaselineTests.audioUrl(guid) }
    }

    private struct World {
        let container: ModelContainer
        let service: EpisodeActionSyncService
        let store: PlaybackBaselineStore
        let episodes: [String: Episode]
    }

    private var tempFiles: [URL] = []
    private var profileIds: [String] = []

    override func tearDown() async throws {
        for url in tempFiles { try? FileManager.default.removeItem(at: url) }
        tempFiles = []
        for profileId in profileIds {
            UserDefaults.standard.removeObject(forKey: "pendingUncompletes_\(profileId)")
        }
        profileIds = []
        try await super.tearDown()
    }

    private func tempFile(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("recent-row-\(name)-\(UUID().uuidString).json")
        tempFiles.append(url)
        return url
    }

    /// A service over an in-memory library holding `specs`, with no sync client (the seeding is pure local
    /// state), and an empty baseline store on a temp file.
    private func makeWorld(_ specs: [EpisodeSpec]) throws -> World {
        let profileId = "test-profile-recent-row-\(UUID().uuidString)"
        profileIds.append(profileId)
        let container = try ModelContainer(
            for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        var podcasts: [Podcast] = []
        var episodes: [String: Episode] = [:]
        for spec in specs {
            let podcast: Podcast
            if let existing = podcasts.first(where: { $0.url == spec.feed }) {
                podcast = existing
            } else {
                podcast = Podcast(url: spec.feed, title: "Pod \(podcasts.count)")
                context.insert(podcast)
                podcasts.append(podcast)
            }
            let episode = Episode(
                guid: spec.guid, title: spec.guid, episodeDescription: nil, audioUrl: spec.url, pubDate: Date(),
                imageUrl: nil, durationSeconds: 3600, link: nil, chaptersUrl: nil, transcriptUrl: nil, podcast: podcast
            )
            episode.isPlayed = spec.played
            episode.listenedSeconds = spec.listened
            context.insert(episode)
            episodes[spec.guid] = episode
        }
        try context.save()
        let service = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { podcasts },
            syncClientProvider: { nil },
            profileIdProvider: { profileId },
            deviceIdProvider: { "test-device" },
            outboxFileURL: tempFile("outbox"),
            completionOutboxFileURL: tempFile("completions")
        )
        service.setSyncStore(nil)
        return World(container: container, service: service,
                     store: PlaybackBaselineStore(fileURL: tempFile("baselines")), episodes: episodes)
    }

    private func row(_ guid: String?, url: String = RecentRowBaselineTests.audioUrl("ep-1"), version: Int64 = 7,
                     completed: Bool = false, position: Double = 600) -> PulledPlaybackVersion {
        PulledPlaybackVersion(episodeUrl: url, episodeGuid: guid, version: version,
                              completed: completed, positionSec: position)
    }

    // MARK: - Seeding half

    /// `local` is the library's `ep-1` (nil: the library holds no such episode). `existing` is the baseline the
    /// store already holds for it. `owed` is something this device has yet to tell the server about it. The expected
    /// baseline is what the store holds after the window.
    func test_seedPlaybackBaselines_table() throws {
        typealias Baseline = (version: Int64, completed: Bool)
        enum Owed { case nothing, completion, uncomplete, relisten }
        let rows: [(name: String, local: (played: Bool, listened: Int)?, existing: Baseline?,
                    owed: Owed, row: PulledPlaybackVersion, expected: Baseline?, seeds: Bool)] = [
            ("agrees", (false, 600), nil, .nothing, row("ep-1", position: 603), (7, false), true),
            ("positionDiffers", (false, 600), nil, .nothing, row("ep-1", position: 900), nil, false),
            ("bothFinished", (true, 100), nil, .nothing, row("ep-1", completed: true, position: 3600), (7, true), true),
            ("finishNotApplied", (false, 600), nil, .nothing, row("ep-1", completed: true, position: 600), nil, false),
            ("olderVersion", (false, 600), (9, false), .nothing, row("ep-1"), (9, false), false),
            ("newerVersion", (false, 600), (5, false), .nothing, row("ep-1"), (7, false), true),
            ("pendingCompletion", (false, 600), nil, .completion, row("ep-1"), nil, false),
            ("pendingUncomplete", (false, 600), nil, .uncomplete, row("ep-1"), nil, false),
            ("localRelisten", (false, 600), nil, .relisten, row("ep-1"), nil, false),
            ("notInLibrary", nil, nil, .nothing, row("ep-1"), nil, false),
            ("noGuidRow", (false, 600), nil, .nothing, row(nil), (7, false), true),
            // An empty guid names nothing: the row takes the bounded URL fallback like a guid-less one.
            ("emptyGuidRow", (false, 600), nil, .nothing, row(""), (7, false), true),
            // The row names a guid the library does not hold, though its URL IS ep-1's: a guid miss is an episode
            // not in the library, not a reason to run the unindexed URL lookup, so it keeps the 0 sentinel.
            ("guidNotInBatch", (false, 600), nil, .nothing, row("some-other-guid"), nil, false),
        ]
        for entry in rows {
            let world = try makeWorld(entry.local.map { [EpisodeSpec(guid: "ep-1", played: $0.played, listened: $0.listened)] } ?? [])
            let url = Self.audioUrl("ep-1")
            if let existing = entry.existing {
                world.store.recordAgreement(episodeUrl: url, version: existing.version, completed: existing.completed)
            }
            switch entry.owed {
            case .nothing: break
            case .completion:
                world.service.enqueueCompletion(PendingCompletion(
                    podcastUrl: Self.feedUrl, episodeUrl: url, episodeGuid: "ep-1", durationSec: 3600, eventTime: Date()))
            case .uncomplete:
                // An undo's uncomplete the server has not yet been told. Nothing else is owed, so this alone blocks the row.
                _ = world.service.beginCancellingPlayState(forGuids: ["ep-1"], pendingUncompletes: ["ep-1": .init(
                    podcastUrl: Self.feedUrl, episodeUrl: url, stamp: Date(),
                    restoredPosition: nil, restoredTotal: nil, restoredTimestamp: nil)])
                XCTAssertEqual(world.service.pendingUncompleteGuids(), ["ep-1"], "[\(entry.name)] precondition")
                XCTAssertTrue(world.service.pendingCompletionGuids().isEmpty, "[\(entry.name)] precondition")
                XCTAssertFalse(world.service.hasRecentLocalRelisten(guid: "ep-1", audioUrl: url), "[\(entry.name)] precondition")
            case .relisten:
                world.service.noteLocalRelisten(guid: "ep-1", audioUrl: url)
            }
            let persistsBefore = world.store.persistCount

            let recorded = world.service.seedPlaybackBaselines(from: [entry.row], into: world.store)

            XCTAssertEqual(recorded, entry.seeds ? 1 : 0, "[\(entry.name)] baselines recorded")
            let baseline = world.store.baseline(for: url)
            XCTAssertEqual(baseline?.syncedVersion, entry.expected?.version, "[\(entry.name)] version")
            XCTAssertEqual(baseline?.syncedCompleted, entry.expected?.completed, "[\(entry.name)] completed")
            XCTAssertEqual(world.store.persistCount - persistsBefore, entry.seeds ? 1 : 0, "[\(entry.name)] persists")
            if entry.seeds, let expected = entry.expected {
                // The gap closing: the next push carries the server's version, not the 0 sentinel.
                XCTAssertEqual(PlaybackReconciler.baseVersionForPush(baseline: baseline), expected.version,
                               "[\(entry.name)] the next push's baseVersion")
            }
        }
    }

    func test_seedPlaybackBaselines_persistsOnce_forAWindow() throws {
        let specs = ["ep-1", "ep-2", "ep-3"].map { EpisodeSpec(guid: $0) }
        let agreeing = specs.map { row($0.guid, url: $0.url, position: 601) }
        let disagreeing = specs.map { row($0.guid, url: $0.url, position: 2000) }

        let seeded = try makeWorld(specs)
        let before = seeded.store.persistCount
        XCTAssertEqual(seeded.service.seedPlaybackBaselines(from: agreeing, into: seeded.store), 3)
        XCTAssertEqual(seeded.store.persistCount - before, 1, "three baselines are one write")

        let none = try makeWorld(specs)
        let noneBefore = none.store.persistCount
        XCTAssertEqual(none.service.seedPlaybackBaselines(from: disagreeing, into: none.store), 0)
        XCTAssertEqual(none.store.persistCount - noneBefore, 0, "a window that seeds nothing writes nothing")
    }

    /// A guid-less row is resolved by the bounded fallback, and only for the first
    /// `seedFallbackLookupLimit` rows of a window: a missed seed leaves the `0` sentinel, which is today's behaviour.
    func test_EDGE_fallbackLookups_areCappedPerWindow() throws {
        let limit = EpisodeActionSyncService.seedFallbackLookupLimit
        let specs = (0..<(limit + 2)).map { EpisodeSpec(guid: "ep-\($0)") }
        let world = try makeWorld(specs)
        let window = specs.map { row(nil, url: $0.url) }

        let recorded = world.service.seedPlaybackBaselines(from: window, into: world.store)

        XCTAssertEqual(recorded, limit)
        XCTAssertNotNil(world.store.baseline(for: specs[limit - 1].url), "the last row inside the cap seeds")
        XCTAssertNil(world.store.baseline(for: specs[limit].url), "the first row past the cap is skipped")
    }

    /// Two subscribed podcasts can share a guid. The batch keeps the episode `firstSubscribed` would: the one in
    /// the LAST subscribed podcast. The row is a finish, so it seeds only against the played copy.
    func test_EDGE_aGuidTwoSubscriptionsShare_resolvesToTheLastSubscribed() throws {
        let secondUrl = "https://example.com/dup-second.mp3"
        let world = try makeWorld([
            EpisodeSpec(guid: "dup", played: false, listened: 600, feed: "https://example.com/first.xml",
                        audio: "https://example.com/dup-first.mp3"),
            EpisodeSpec(guid: "dup", played: true, listened: 100, feed: "https://example.com/second.xml",
                        audio: secondUrl),
        ])
        let url = secondUrl

        let recorded = world.service.seedPlaybackBaselines(
            from: [row("dup", url: url, completed: true, position: 3600)], into: world.store)

        XCTAssertEqual(recorded, 1, "the last-subscribed (played) copy is the one compared")
        XCTAssertEqual(world.store.baseline(for: url), PlaybackBaseline(syncedVersion: 7, syncedCompleted: true))
    }

    // MARK: - Scenario

    /// Another device relistened a finished episode: this device's baseline said (7, finished), the window carries
    /// an un-complete and a `v8, completed false` row. Applying the un-complete resets this device's copy, so it
    /// agrees with the row, and the seed moves the baseline to (8, unfinished). A baseline still saying "finished"
    /// would keep the now-playing gate shut for an episode the listener is replaying.
    func test_Scenario_aRelistenElsewhere_reopensThisDevicesNowPlayingClaim() throws {
        let world = try makeWorld([EpisodeSpec(guid: "ep-1", played: true, listened: 100)])
        let url = Self.audioUrl("ep-1")
        world.store.recordAgreement(episodeUrl: url, version: 7, completed: true)
        // With no library row the baseline alone decides the gate (`playedLocally: nil`), so this is where a stale
        // `syncedCompleted: true` bites: before the seed the claim is withheld.
        func claimWithheldByTheBaseline() -> Bool {
            PlayerManager.withholdsNowPlayingClaim(
                nowPlaying: true, claimsCompleted: false,
                agreedFinished: world.store.baseline(for: url)?.syncedCompleted == true,
                playedLocally: nil, relistenChosen: false)
        }
        XCTAssertTrue(claimWithheldByTheBaseline(), "precondition: the pre-seed baseline (7, finished) shuts the gate")

        XCTAssertTrue(world.service.applyUncompletedChanges([UncompletedStateChange(guid: "ep-1")]))
        let recorded = world.service.seedPlaybackBaselines(
            from: [row("ep-1", version: 8, completed: false, position: 0)], into: world.store)

        XCTAssertEqual(recorded, 1)
        let baseline = world.store.baseline(for: url)
        XCTAssertEqual(baseline, PlaybackBaseline(syncedVersion: 8, syncedCompleted: false))
        XCTAssertFalse(claimWithheldByTheBaseline(), "the seeded (8, unfinished) baseline reopens the gate")
        let episode = try XCTUnwrap(world.episodes["ep-1"])
        XCTAssertFalse(PlayerManager.withholdsNowPlayingClaim(
            nowPlaying: true, claimsCompleted: false, agreedFinished: baseline?.syncedCompleted == true,
            playedLocally: episode.isPlayed, relistenChosen: false))
    }
}

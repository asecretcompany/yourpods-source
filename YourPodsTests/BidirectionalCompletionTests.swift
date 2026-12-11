import XCTest
import SwiftData
@testable import YourPods

/// TDD tests for bidirectional completion ingest.
///
/// Root cause: `applyCompletedChanges` only applied `completed:true` from the server delta.
/// A relisten or re-add on another device pushes `completed:false` to the server, but iOS
/// never consumed it — so the played state stayed stale on this device.
///
/// Fix: `parseRecentResponse` now emits `UncompletedStateChange` for each `completed:false`
/// state; `applyUncompletedChanges` clears `isPlayed`/`listenedSeconds` with a
/// pending-completion guard so a locally just-finished episode is never reverted mid-cycle.
@MainActor
final class BidirectionalCompletionTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var testCompletionOutboxURL: URL!
    private let testProfileId = "test-bidirectional"
    private let testDeviceId  = "test-device-bidirectional"

    override func setUp() async throws {
        try await super.setUp()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        testCompletionOutboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-bidirectional-outbox-\(UUID().uuidString).json")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: testCompletionOutboxURL)
        container = nil
        context = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeService(
        subscriptions: [Podcast] = [],
        client: (any SyncClient)? = nil
    ) -> EpisodeActionSyncService {
        let subs = subscriptions
        return EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { subs },
            syncClientProvider: { client },
            profileIdProvider: { self.testProfileId },
            deviceIdProvider: { self.testDeviceId },
            completionOutboxFileURL: self.testCompletionOutboxURL
        )
    }

    private func insertPlayedEpisode(guid: String = "ep-guid-1") -> (Podcast, Episode) {
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Test Podcast")
        context.insert(podcast)
        let episode = Episode(
            guid: guid,
            title: "Test Episode",
            audioUrl: "https://example.com/\(guid).mp3",
            podcast: podcast
        )
        episode.isPlayed = true
        episode.listenedSeconds = 1800
        context.insert(episode)
        return (podcast, episode)
    }

    // MARK: - 1. parseRecentResponse emits UncompletedStateChange for completed:false

    func test_parseRecent_emitsUncompletedChange_forCompletedFalse() throws {
        // `clientUpdatedAt` is load-bearing, not decoration: it is what makes this a
        // deliberate un-complete rather than an empty row. Both writers that mean it
        // stamp one (`/queue/add` via COALESCE(nil, NOW()), `/playback/uncomplete` with
        // the client's own time); stub / gPodder-bridge / legacy rows leave it NULL and
        // must NOT reach this channel. See `UncompleteRequiresEventTimeTests`.
        let json = #"""
        {"states":[{"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/ep1.mp3","positionSec":0,"completed":false,"clientUpdatedAt":"2026-08-20T10:15:00.123Z"}]}
        """#.data(using: .utf8)!

        let parsed = try YourPodsProClient.parseRecentResponse(json)

        XCTAssertEqual(parsed.uncompleted.map(\.guid), ["https://example.com/ep1.mp3"],
                       "completed:false should emit one UncompletedStateChange")
        XCTAssertTrue(parsed.completed.isEmpty,
                      "completed:false must NOT emit a CompletedStateChange")
    }

    func test_parseRecent_noUncompletedChange_forCompletedTrue() throws {
        let json = #"""
        {"states":[{"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/ep1.mp3","positionSec":3600,"completed":true}]}
        """#.data(using: .utf8)!

        let parsed = try YourPodsProClient.parseRecentResponse(json)

        XCTAssertTrue(parsed.uncompleted.isEmpty,
                      "completed:true must NOT emit an UncompletedStateChange")
        XCTAssertEqual(parsed.completed.count, 1,
                       "completed:true should emit exactly one CompletedStateChange")
    }

    func test_parseRecent_noUncompletedChange_forCompletedAbsent() throws {
        let json = #"""
        {"states":[{"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/ep1.mp3","positionSec":120}]}
        """#.data(using: .utf8)!

        let parsed = try YourPodsProClient.parseRecentResponse(json)

        XCTAssertTrue(parsed.uncompleted.isEmpty,
                      "absent completed field must NOT emit an UncompletedStateChange")
        XCTAssertTrue(parsed.completed.isEmpty,
                      "absent completed field must NOT emit a CompletedStateChange")
    }

    func test_parseRecent_prefersEpisodeGuid_overEpisodeUrl() throws {
        // Carries `clientUpdatedAt` for the same reason as above — this fixture describes
        // a genuine un-complete, and a genuine one always has an event time.
        let json = #"""
        {"states":[{"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/ep1.mp3","episodeGuid":"stable-guid-abc","positionSec":0,"completed":false,"clientUpdatedAt":"2026-08-20T10:15:00.123Z"}]}
        """#.data(using: .utf8)!

        let parsed = try YourPodsProClient.parseRecentResponse(json)

        XCTAssertEqual(parsed.uncompleted.map(\.guid), ["stable-guid-abc"],
                       "UncompletedStateChange should use episodeGuid when present")
    }

    func test_parseRecent_noUncompletedChange_forHighPositionCompletedFalse() throws {
        // A device paused near the end of an episode: completed:false but positionSec is high.
        // This is NOT a genuine relisten/re-add — emitting an UncompletedStateChange here
        // would un-play an episode that applyActionsForPodcast's position>=threshold
        // inference just marked played (played->unplayed regression). Must NOT emit.
        let json = #"""
        {"states":[{"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/ep1.mp3","positionSec":3492,"completed":false}]}
        """#.data(using: .utf8)!

        let parsed = try YourPodsProClient.parseRecentResponse(json)

        XCTAssertTrue(parsed.uncompleted.isEmpty,
                      "completed:false with high positionSec must NOT emit an UncompletedStateChange")
        XCTAssertTrue(parsed.completed.isEmpty,
                      "completed:false must NOT emit a CompletedStateChange")
    }

    // MARK: - 2. applyUncompletedChanges clears isPlayed and listenedSeconds

    func test_applyUncompleted_clearsIsPlayed_andListenedSeconds() {
        let (podcast, episode) = insertPlayedEpisode(guid: "ep-guid-1")
        XCTAssertTrue(episode.isPlayed)
        XCTAssertEqual(episode.listenedSeconds, 1800)

        let service = makeService(subscriptions: [podcast])
        let changes = [UncompletedStateChange(guid: "ep-guid-1")]
        service.applyUncompletedChanges(changes)

        XCTAssertFalse(episode.isPlayed,
                       "applyUncompletedChanges must set isPlayed=false")
        XCTAssertEqual(episode.listenedSeconds, 0,
                       "applyUncompletedChanges must reset listenedSeconds to 0")
    }

    func test_applyUncompleted_noOp_whenAlreadyUnplayed() {
        let (podcast, episode) = insertPlayedEpisode(guid: "ep-guid-2")
        episode.isPlayed = false
        episode.listenedSeconds = 0

        let service = makeService(subscriptions: [podcast])
        let changes = [UncompletedStateChange(guid: "ep-guid-2")]
        service.applyUncompletedChanges(changes)

        // Should not crash, and state stays unplayed
        XCTAssertFalse(episode.isPlayed)
        XCTAssertEqual(episode.listenedSeconds, 0)
    }

    func test_applyUncompleted_emptyChanges_isNoOp() {
        let (podcast, episode) = insertPlayedEpisode(guid: "ep-guid-3")
        let service = makeService(subscriptions: [podcast])
        service.applyUncompletedChanges([])

        // No mutations, episode stays played
        XCTAssertTrue(episode.isPlayed)
        XCTAssertEqual(episode.listenedSeconds, 1800)
    }

    // MARK: - 3. Guard: pending completion in outbox blocks applyUncompletedChanges

    func test_applyUncompleted_skipsGuid_whenInPendingCompletionOutbox() {
        let (podcast, episode) = insertPlayedEpisode(guid: "ep-guid-pending")

        let service = makeService(subscriptions: [podcast])

        // Enqueue a pending completion for this episode so it's in the outbox
        let pending = PendingCompletion(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-guid-pending.mp3",
            episodeGuid: "ep-guid-pending",
            durationSec: 3600,
            eventTime: Date()
        )
        service.enqueueCompletion(pending)

        // Verify it's in the outbox
        XCTAssertTrue(service.pendingCompletionGuids().contains("ep-guid-pending"),
                      "Precondition: guid must be in the pending outbox")

        // Now try to un-complete it — should be blocked by the guard
        let changes = [UncompletedStateChange(guid: "ep-guid-pending")]
        service.applyUncompletedChanges(changes)

        XCTAssertTrue(episode.isPlayed,
                      "Episode with pending local completion must NOT be un-played by the server delta")
        XCTAssertEqual(episode.listenedSeconds, 1800,
                       "listenedSeconds must remain untouched for guarded episodes")
    }

    // MARK: - 4. markUnplayedIfNeeded churn guard

    func test_markUnplayedIfNeeded_flipsIsPlayed() {
        let episode = Episode(
            guid: "churn-guid",
            title: "Churn Test",
            audioUrl: "https://example.com/churn.mp3"
        )
        episode.isPlayed = true
        episode.listenedSeconds = 900

        episode.markUnplayedIfNeeded()

        XCTAssertFalse(episode.isPlayed)
        XCTAssertEqual(episode.listenedSeconds, 0)
    }

    func test_markUnplayedIfNeeded_noOp_whenAlreadyUnplayed() {
        let episode = Episode(
            guid: "noop-guid",
            title: "No-op Test",
            audioUrl: "https://example.com/noop.mp3"
        )
        episode.isPlayed = false
        episode.listenedSeconds = 0

        episode.markUnplayedIfNeeded()

        XCTAssertFalse(episode.isPlayed)
        XCTAssertEqual(episode.listenedSeconds, 0)
    }

    // MARK: - Audit 05.11: a pulled position outside Int's range is dropped, not a trap

    func test_wholeSecondsFromWire_table() {
        let rows: [(Double, Int?)] = [(1234.9, 1234), (0, 0), (-3, -3), (1e300, nil), (.infinity, nil), (.nan, nil)]
        for (input, expected) in rows {
            XCTAssertEqual(EpisodeActionSyncService.wholeSeconds(fromWire: input), expected, "input \(input)")
        }
    }

    /// `Int(_: Double)` traps on an out-of-range value, and a trapping test wedges `xcodebuild`, so the two pull sites
    /// are pinned by their source: neither may convert a wire `Double` with the trapping initializer.
    func test_noTrappingIntConversionOfPulledSeconds() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sites = [("YourPods/YourPods/Networking/YourPodsProClient.swift", "parseRecentResponse"),
                     ("YourPods/YourPods/Services/Sync/EpisodeActionSyncService.swift", "seedPlaybackBaselines")]
        for (file, function) in sites {
            let source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            let body = try XCTUnwrap(MainActorLibraryTraversalGuardTests.functionBody(named: function, in: source))
            XCTAssertNil(body.range(of: #"Int\((action|row)\.(positionSec|durationSec)\)|map \{ Int\(\$0\) \}|\? Int\(\$0\)"#,
                                    options: .regularExpression), "\(function) converts a wire Double with a trapping Int(_:)")
        }
    }

    func test_parseRecent_outOfRangePosition_emitsNoAction_andKeepsTheRowsOtherChannels() throws {
        let json = #"""
        {"states":[{"podcastUrl":"p","episodeUrl":"e","positionSec":1e300,"hidden":true},
                   {"podcastUrl":"p","episodeUrl":"f","positionSec":12,"durationSec":1e300,"favorited":true}]}
        """#.data(using: .utf8)!

        let parsed = try YourPodsProClient.parseRecentResponse(json)

        XCTAssertEqual(parsed.actions.map(\.episode), ["f"], "the unusable position carries no play action")
        XCTAssertEqual(parsed.actions.first?.position, 12)
        XCTAssertNil(parsed.actions.first?.total, "an unusable duration is no duration")
        XCTAssertEqual(parsed.hidden.map(\.guid), ["e"], "the row's hidden change still arrives")
        XCTAssertEqual(parsed.favorited.map(\.guid), ["f"])
        XCTAssertNil(parsed.favorited.first?.snapshot?.durationSeconds)
    }

    /// The same rule for the player's two wire reads (audit 05.11 review): the queue pull's `QueueSyncItem` and the
    /// now-playing read's `ProPlaybackState` carry the same unchecked doubles, and a trap in `reconcileNowPlaying` repeats on
    /// every launch and foreground sync.
    func test_noTrappingIntConversionOfWireSeconds_inPlayerManager() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/State/PlayerManager.swift"), encoding: .utf8)
        let pattern = #"Int\((syncItem|state|serverState|loadedRow|fallback)\.(positionSec|durationSec)|"#
            + #"[dD]urationSec\.map \{ Int\(\$0\) \}|Int\(\$0\.positionSec|Int\((prompt\.)?serverPosition\)"#
        let offenders = source.components(separatedBy: "\n").enumerated()
            .filter { $0.element.range(of: pattern, options: .regularExpression) != nil }
            .map { "\($0.offset + 1): \($0.element.trimmingCharacters(in: .whitespaces).prefix(90))" }
        XCTAssertEqual(offenders, [], "PlayerManager converts a wire Double with a trapping Int(_:)")
    }

    /// The same rule for the sites the first two guards did not name: every remaining `Int(_:)` of a `Double` that a server,
    /// a feed or the paired phone can fill. `GET /sync-conflicts` rows and the stats figures are unchecked float64; an
    /// `itunes:episode` of `1e300` parses as a `Double`; a gPodder action's `position` is an unbounded `Int` that the percent
    /// multiplies; and a chapter start crosses WatchConnectivity to a Watch whose `Int` is 32 bits.
    func test_noTrappingIntConversionOfWireDoubles_atTheRemainingSites() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sites: [(file: String, pattern: String)] = [
            ("YourPods/YourPods/Services/Sync/ProSyncOrchestrator.swift", #"Int\(sc\.|sc\.duration\.map \{ Int\("#),
            ("YourPods/YourPods/Views/ProStatsView.swift", #"Int\(secs\)|Int\(trend"#),
            ("YourPods/YourPods/Views/EpisodeRow.swift", #"episodeNumber\.map \{ Int\(|Int\(epNum\)"#),
            ("YourPods/YourPods/Views/EpisodeDetailSheet.swift", #"episodeNumber\.map \{ Int\(|Int\(epNum\)"#),
            ("YourPods/YourPods/Views/EpisodeActivityView.swift", #"Int\(Double\(position\)"#),
            ("YourPodsWatch/PlayerView.swift", #"Int\(chapter\.startTime\)"#),
        ]
        var offenders: [String] = []
        for site in sites {
            let source = try String(contentsOf: root.appendingPathComponent(site.file), encoding: .utf8)
            for (index, line) in source.components(separatedBy: "\n").enumerated()
            where line.range(of: site.pattern, options: .regularExpression) != nil {
                offenders.append("\(site.file):\(index + 1): \(line.trimmingCharacters(in: .whitespaces).prefix(80))")
            }
        }
        XCTAssertEqual(offenders, [], "a wire, feed or Watch-payload Double is converted with a trapping Int(_:)")
    }
}

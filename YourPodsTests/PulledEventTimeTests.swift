import SwiftData
import XCTest
@testable import YourPods

/// The sync contract on the pull side: a pulled `GET /playback/recent` row is judged by the
/// time its position was heard (`clientUpdatedAt`), never by the time the server last touched
/// the row (`updatedAt`).
///
/// The server bumps `updatedAt` on a write whose position it rejected, on a bare star or hide
/// (`SET favorited = TRUE, updated_at = NOW()`), and on every merge. `parseRecentResponse`
/// stamped each pulled `EpisodeAction` from it, so after one of those the row looked newer than
/// this device's unpushed progress: the pull seated it, Server Wins moved the place back, and Ask
/// raised a conflict sheet.
///
/// Two halves. The fixture half pins the stamp on the server's own captured response. The
/// behaviour half drives the real `YourPodsProClient` through a stubbed session, because
/// `EpisodeActionSyncService` branches on the concrete Pro type and a protocol mock would take
/// the gPodder path and prove nothing.
@MainActor
final class PulledEventTimeTests: XCTestCase {

    // MARK: - Mock transport

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var body = Data()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200,
                httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    // MARK: - Fixture half

    /// The server's own captured response, vendored byte for byte (see the `.provenance.json` beside it).
    /// Row 1 carries both stamps, row 2 a `null` `clientUpdatedAt` (a bare star or hide created it),
    /// row 3 both again with `updatedAt` an arrival later than the event.
    func test_theServersRecentFixture_stampsEachRowWithItsEventTime() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/playback-recent-response.json")
        let data = try Data(contentsOf: url)

        let parsed = try YourPodsProClient.parseRecentResponse(data)

        XCTAssertEqual(
            parsed.actions.map(\.timestamp),
            [
                1_781_254_798,  // 08:59:58.412Z: clientUpdatedAt, not updatedAt 09:00:00Z
                1_781_255_100,  // 09:05:00Z: clientUpdatedAt is null, so updatedAt
                1_781_258_391,  // 09:59:51.077Z: clientUpdatedAt, not updatedAt 10:00:00Z
            ],
            "each pulled row must carry the time it was heard; only a row with no stamp may fall back to updatedAt"
        )
    }

    // MARK: - Behaviour half

    private static let feedUrl = "https://example.com/feed.xml"
    private static let audioUrl = "https://example.com/ep-1.mp3"
    private static let localPosition = 1200

    /// One isolated service over an in-memory store holding `ep-1` at `localPosition`, and the
    /// profile id its action-map file is filed under.
    private struct Harness {
        let container: ModelContainer
        let service: EpisodeActionSyncService
        let episode: Episode
        let profileId: String
    }

    private var profileIds: [String] = []

    override func tearDown() async throws {
        for profileId in profileIds {
            UserDefaults.standard.removeObject(forKey: "lastEpisodeActionSync_\(profileId)")
            UserDefaults.standard.removeObject(forKey: "lastEpisodeActionSyncToken_\(profileId)")
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.actionMapFileURL(forProfile: profileId))
        }
        profileIds = []
        UserDefaults.standard.removeObject(forKey: "syncConflictCounts")
        MockURLProtocol.body = Data()
        try await super.tearDown()
    }

    /// The `PlaybackDeltaCursorTests` harness: a real `YourPodsProClient` over `MockURLProtocol`, no
    /// `SyncStore`, device id `test-device`. The pull seats into this service's own map.
    private func makeHarness() throws -> Harness {
        let profileId = "test-profile-event-time-\(UUID().uuidString)"
        profileIds.append(profileId)

        let container = try ModelContainer(
            for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let podcast = Podcast(url: Self.feedUrl, title: "Pod")
        context.insert(podcast)
        let episode = Episode(
            guid: "ep-1", title: "Episode 1", episodeDescription: nil,
            audioUrl: Self.audioUrl, pubDate: Date(), imageUrl: nil,
            durationSeconds: 3600, link: nil, chaptersUrl: nil, transcriptUrl: nil,
            podcast: podcast
        )
        episode.listenedSeconds = Self.localPosition
        context.insert(episode)
        try context.save()

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockURLProtocol.self]
        let client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: URLSession(configuration: sessionConfig)
        )
        let service = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [podcast] in [podcast] },
            syncClientProvider: { client },
            profileIdProvider: { profileId },
            deviceIdProvider: { "test-device" },
            outboxFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("event-time-outbox-\(UUID().uuidString).json"),
            completionOutboxFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("event-time-completions-\(UUID().uuidString).json")
        )
        service.setSyncStore(nil)
        return Harness(container: container, service: service, episode: episode, profileId: profileId)
    }

    private static func iso8601(_ epoch: Int) -> String {
        ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }

    /// One `/playback/recent` row for `ep-1`. A `nil` `clientUpdatedAt` is the JSON `null`. A `version` adds the `version` key;
    /// `includeCompleted: false` leaves the `completed` key out. The defaults give the row the original tests were written on.
    private static func recentResponse(position: Int, clientUpdatedAt: Int?, updatedAt: Int,
                                       version: Int64? = nil, includeCompleted: Bool = true) -> Data {
        let clientUpdatedAtLiteral = clientUpdatedAt.map { "\"\(iso8601($0))\"" } ?? "null"
        let versionLine = version.map { "\n      \"version\": \($0)," } ?? ""
        let completedLine = includeCompleted ? "\n      \"completed\": false," : ""
        return Data("""
        {
          "states": [
            {
              "podcastUrl": "\(feedUrl)",
              "episodeUrl": "\(audioUrl)",
              "episodeGuid": "ep-1",
              "positionSec": \(position),
              "durationSec": 3600,\(completedLine)\(versionLine)
              "hidden": false,
              "updatedAt": "\(iso8601(updatedAt))",
              "clientUpdatedAt": \(clientUpdatedAtLiteral)
            }
          ],
          "timestamp": "\(iso8601(updatedAt))"
        }
        """.utf8)
    }

    /// This device last played `ep-1` to 20:00 two minutes ago, and has not pushed it (the outbox is
    /// not involved: `sendActionLocally` only seeds the map). The server holds 10:00. What the pull
    /// does depends on which of the row's two times is compared with the local stamp.
    ///
    /// - `starBump`: the server's row is 10 minutes older than the local play, but a star elsewhere
    ///   bumped `updatedAt` a minute past it. Gating on `updatedAt` seated the older row.
    /// - `newer`: a later device really did play to 10:00 after this one: the stamp leads the local
    ///   play, so the row is seated, and a backward adopt under Server Wins is accepted.
    /// - `tie`: an equal event time is not older, so it seats.
    /// - `legacyNoStamp`: a row with no `clientUpdatedAt` has only `updatedAt` to go on.
    ///
    /// The conflict list is what `syncEpisodeActions` returns: under `.ask` and `.deviceWins` it records
    /// every seated row that differs from the device by more than the gap. Under `.serverWins` it records
    /// none (audit 05.3): the row is seated and applied, and a conflict there made
    /// `PlayerManager.syncPlaybackState` skip the catch-up. A pulled Pro row carries no device, so
    /// same-device suppression never applies.
    func test_pulledRow_seatsOnlyWhenItsEventTimeIsNotOlder() async throws {
        let rows: [(name: String, serverPos: Int, clientUpdatedAtOffset: Int?, updatedAtOffset: Int,
                    strategy: SyncStrategy, listened: Int, conflicts: Int)] = [
            ("starBump", 600, -600, 60, .serverWins, 1200, 0),
            ("starBump", 600, -600, 60, .ask, 1200, 0),
            ("starBump", 600, -600, 60, .deviceWins, 1200, 0),
            ("newer", 600, 30, 60, .serverWins, 600, 0),
            ("newer", 600, 30, 60, .ask, 1200, 1),
            ("newer", 600, 30, 60, .deviceWins, 1200, 1),
            ("tie", 600, 0, 60, .serverWins, 600, 0),
            ("tie", 600, 0, 60, .deviceWins, 1200, 1),
            ("legacyNoStamp", 600, nil, 60, .serverWins, 600, 0),
            ("legacyNoStamp", 600, nil, 60, .deviceWins, 1200, 1),
        ]

        for row in rows {
            let harness = try makeHarness()
            let localStamp = Int(Date().timeIntervalSince1970) - 120

            harness.service.sendActionLocally(EpisodeAction(
                podcast: Self.feedUrl, episode: Self.audioUrl, guid: "ep-1", action: "play",
                timestamp: localStamp, position: Self.localPosition, started: 0, total: 3600,
                device: "test-device"
            ))
            XCTAssertEqual(
                harness.service.actionMap["ep-1"]?.position, Self.localPosition,
                "\(row.name)/\(row.strategy): the local row must be filed under the canonical key before the pull"
            )

            MockURLProtocol.body = Self.recentResponse(
                position: row.serverPos,
                clientUpdatedAt: row.clientUpdatedAtOffset.map { localStamp + $0 },
                updatedAt: localStamp + row.updatedAtOffset
            )
            let conflicts = try await harness.service.syncEpisodeActions(force: false, strategy: row.strategy)

            XCTAssertEqual(
                harness.episode.listenedSeconds, row.listened,
                "\(row.name)/\(row.strategy): the saved place"
            )
            XCTAssertEqual(
                conflicts.count, row.conflicts,
                "\(row.name)/\(row.strategy): the conflicts raised"
            )
        }
    }

    // MARK: - This device's own echo raises no pull conflict

    /// This device's step 5d push landed at 12:30 (v2), but the map and
    /// the saved place still hold 12:00, the echo of the cycle before. The next pull returns the push's own row, and the
    /// pull site compared two of this device's own writes and asked about them. A row whose `version` is at or
    /// below the version this device last agreed on is its own state, or older. A row with no version falls back to its
    /// event second matching the newest stamp this device landed this launch. A version with no baseline, or one above
    /// it, still prompts; so does a version with no `completed` (it is not carried as a version).
    ///
    /// Only the prompt goes: the row is seated either way. `.serverWins` and `.deviceWins` only: with no `SyncStore` the
    /// main-context apply raises its own `.ask` conflict for any pulled row. Server Wins returns no pull conflict at all
    /// (audit 05.3), but still seats the row and records the own-echo key, which `ServerWinsCatchUpTests` relies on.
    func test_pulledRow_thisDevicesOwnEcho_raisesNoPullConflict() async throws {
        let t1 = Int(Date().timeIntervalSince1970) - 120
        let t2 = t1 + 30
        let landedOnT2 = Date(timeIntervalSince1970: TimeInterval(t2) + 0.4)
        let rows: [(name: String, version: Int64?, completed: Bool, synced: Int64?, landed: Date?, expected: Int)] = [
            ("the row is this device's acked write", 2, true, 2, landedOnT2, 0),
            ("older than this device's agreement", 2, true, 3, nil, 0),
            ("EDGE: another writer after this device's ack, stamp still ours", 3, true, 2, landedOnT2, 1),
            ("EDGE: version but no baseline", 2, true, nil, landedOnT2, 1),
            ("no version, event second is this device's landed write", nil, true, nil, landedOnT2, 0),
            ("no version, a different second", nil, true, nil, Date(timeIntervalSince1970: TimeInterval(t2 - 1)), 1),
            ("no version, nothing landed this launch", nil, true, nil, nil, 1),
            ("EDGE: version without completed reads as no version", 2, false, 2, nil, 1),
        ]

        for row in rows {
            for strategy in [SyncStrategy.serverWins, .deviceWins] {
                let harness = try makeHarness()
                harness.episode.listenedSeconds = 720
                let baselineFile = FileManager.default.temporaryDirectory
                    .appendingPathComponent("own-echo-baselines-\(UUID().uuidString).json")
                defer { try? FileManager.default.removeItem(at: baselineFile) }
                let store = PlaybackBaselineStore(fileURL: baselineFile)
                harness.service.playbackBaselinesProvider = { store }
                if let synced = row.synced {
                    store.recordAgreement(episodeUrl: Self.audioUrl, version: synced, completed: false)
                }
                if let landed = row.landed {
                    store.recordLandedWrite(episodeUrl: Self.audioUrl, stamp: landed)
                }
                // The cycle-2 echo, seated by the previous pull: a pulled Pro row carries no device.
                harness.service.sendActionLocally(EpisodeAction(
                    podcast: Self.feedUrl, episode: Self.audioUrl, guid: "ep-1", action: "play",
                    timestamp: t1, position: 720, started: 0, total: 3600, device: nil
                ))

                MockURLProtocol.body = Self.recentResponse(
                    position: 750, clientUpdatedAt: t2, updatedAt: t2 + 1,
                    version: row.version, includeCompleted: row.completed
                )
                let conflicts = try await harness.service.syncEpisodeActions(force: false, strategy: strategy)

                XCTAssertEqual(conflicts.count, strategy == .serverWins ? 0 : row.expected,
                               "\(row.name)/\(strategy): the conflicts raised")
                XCTAssertEqual(harness.service.actionMap["ep-1"]?.position, 750,
                               "\(row.name)/\(strategy): an own echo suppresses the prompt, never the merge")
                XCTAssertEqual(harness.service.lastPullOwnEchoKeys, row.expected == 0 ? ["ep-1"] : [],
                               "\(row.name)/\(strategy): the keys recorded as this device's own echo")
            }
        }
    }
}

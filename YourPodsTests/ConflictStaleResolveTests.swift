import XCTest
import SwiftData
@testable import YourPods

/// `409 {"code":"conflict_stale"}` from `POST /sync-conflicts/resolve{,-all}` means
/// **refresh the list**, not *retry* — per the sync contract and the corresponding
/// server change.
///
/// The server now revalidates a conflict row against live `playback_states` before
/// resolving it, and refuses when the row no longer describes current state. Refusing is
/// the correct answer: the previous behaviour wrote the row's frozen snapshot over live
/// state authoritatively, which is how a conflict "resolved" to a position nobody was at.
///
/// Two things have to be true on this side of the wire:
///
/// 1. **It is not the queue's 409.** `/queue/sync` returns 409 for a stale `baseVersion`,
///    and the caller re-pulls, re-merges and retries. Retrying a stale *conflict* re-sends
///    the same dead row and gets the same 409 forever. One status code, two meanings —
///    distinguished by the body's `code`, which is why the server sends one.
/// 2. **It is not a silent no-op.** The row the user answered is gone server-side and can
///    never resolve; leaving it on screen offers a button that cannot work. Dropping it
///    without re-reading leaves the sheet showing a list the server has already changed.
@MainActor
final class ConflictStaleResolveTests: XCTestCase {

    // MARK: - Per-path mock

    /// Routes by path so one test can answer the upload and the resolve differently —
    /// `resolveConflict` reports through `uploadEpisodeActions` first and only then makes
    /// the authoritative write, and the two must not share a canned response.
    private final class PathMockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var responses: [String: (Int, Data)] = [:]
        /// Answers for one path in the order they are asked, ahead of `responses`: the first request takes the first,
        /// and a path whose queue is empty falls back to `responses`. For a batch whose rows must be answered differently.
        nonisolated(unsafe) static var queuedResponses: [String: [(Int, Data)]] = [:]
        nonisolated(unsafe) static var requestedPaths: [String] = []
        /// Full URLs, in order — the read-back is a GET whose episode lives in the query.
        nonisolated(unsafe) static var requestedURLs: [URL] = []
        /// Request bodies keyed by path, in the order they were sent.
        nonisolated(unsafe) static var bodies: [(path: String, data: Data)] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let path = request.url?.path ?? ""
            Self.requestedPaths.append(path)
            if let url = request.url { Self.requestedURLs.append(url) }
            if let stream = request.httpBodyStream {
                stream.open()
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read > 0 { data.append(buffer, count: read) }
                }
                stream.close()
                Self.bodies.append((path, data))
            } else if let body = request.httpBody {
                Self.bodies.append((path, body))
            }
            let (status, body): (Int, Data)
            if var queued = Self.queuedResponses[path], !queued.isEmpty {
                (status, body) = queued.removeFirst()
                Self.queuedResponses[path] = queued
            } else {
                (status, body) = Self.responses[path] ?? (200, Data("{}".utf8))
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var client: YourPodsProClient!
    private var container: ModelContainer!
    private var context: ModelContext!
    private var tempDir: URL!

    private let resolvePath = "/api/yourpods/sync-conflicts/resolve"
    private let resolveAllPath = "/api/yourpods/sync-conflicts/resolve-all"
    private let uploadPath = "/api/yourpods/episode-actions"

    private static let staleBody = Data(
        #"{"error":"conflict is no longer current — refresh GET /sync-conflicts","code":"conflict_stale"}"#.utf8
    )

    override func setUp() async throws {
        try await super.setUp()
        resetMock()
        // `makeSheetWorld()` builds a `PlayerManager`, which restores the persisted current item and queue.
        clearAudioPersistenceDefaults()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("conflict-stale-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PathMockURLProtocol.self]
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: URLSession(configuration: config)
        )
        let modelConfig = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: modelConfig)
        context = container.mainContext
    }

    private func resetMock() {
        PathMockURLProtocol.responses = [:]
        PathMockURLProtocol.queuedResponses = [:]
        PathMockURLProtocol.requestedPaths = []
        PathMockURLProtocol.requestedURLs = []
        PathMockURLProtocol.bodies = []
    }

    override func tearDown() async throws {
        resetMock()
        clearAudioPersistenceDefaults()
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        client = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - The wire

    func test_resolve_409WithConflictStaleCode_isDistinguishable() async {
        PathMockURLProtocol.responses[resolvePath] = (409, Self.staleBody)

        do {
            try await client.resolveConflict(
                episodeUrl: "https://cdn.example.com/ep1.mp3",
                podcastUrl: nil, position: 828, duration: 3600
            )
            XCTFail("a refused resolution must throw, not report success")
        } catch {
            XCTAssertEqual(error as? YourPodsProError, .conflictStale,
                           "a stale conflict is not the queue's retryable 409 — retrying re-sends the same dead row forever")
        }
    }

    /// The queue's 409 must keep meaning what it meant. `/queue/sync` answers 409 for a
    /// stale `baseVersion` and the caller re-pulls and retries; folding it into the stale
    /// case would turn a recoverable queue push into a refresh that never retries.
    func test_resolve_409WithoutTheCode_staysTheRetryableConflict() async {
        PathMockURLProtocol.responses[resolvePath] = (409, Data(#"{"error":"version conflict"}"#.utf8))

        do {
            try await client.resolveConflict(
                episodeUrl: "https://cdn.example.com/ep1.mp3",
                podcastUrl: nil, position: 828, duration: 3600
            )
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? YourPodsProError, .conflict)
        }
    }

    /// A 409 with no body at all — nothing to read a code out of — must not be guessed
    /// into the stale case.
    func test_resolve_409WithAnEmptyBody_staysTheRetryableConflict() async {
        PathMockURLProtocol.responses[resolvePath] = (409, Data())

        do {
            try await client.resolveConflict(
                episodeUrl: "https://cdn.example.com/ep1.mp3",
                podcastUrl: nil, position: 828, duration: 3600
            )
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? YourPodsProError, .conflict)
        }
    }

    func test_resolveAll_409WithConflictStaleCode_isDistinguishable() async {
        PathMockURLProtocol.responses[resolveAllPath] = (409, Self.staleBody)

        do {
            try await client.resolveAllConflicts(strategy: "device")
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? YourPodsProError, .conflictStale)
        }
    }

    // MARK: - What the service reports

    private func makeService() -> EpisodeActionSyncService {
        EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [] },
            syncClientProvider: { self.client },
            profileIdProvider: { "test-profile-stale" },
            deviceIdProvider: { "yourpods-iPhone-stale" }
        )
    }

    private func conflict() -> SyncConflict {
        SyncConflict(
            episodeGuid: "guid-stale-1",
            episodeTitle: "Episode One",
            podcastTitle: "Test Show",
            podcastUrl: "https://feeds.example.com/show.xml",
            artworkUrl: nil,
            audioUrl: "https://cdn.example.com/ep1.mp3",
            localPosition: 828,
            serverPosition: 2167,
            serverTimestamp: 0,
            totalDuration: 3600,
            occurrenceCount: 1
        )
    }

    func test_resolveConflict_staleRow_reportsStale() async {
        PathMockURLProtocol.responses[resolvePath] = (409, Self.staleBody)

        let outcome = await makeService().resolveConflict(conflict(), chosenPosition: 828)

        XCTAssertEqual(outcome, .stale,
                       "the caller has to tell 'this row is gone, re-read the list' from 'that failed, try again'")
    }

    func test_resolveConflict_success_reportsLanded() async {
        let outcome = await makeService().resolveConflict(conflict(), chosenPosition: 828)

        XCTAssertEqual(outcome, .landed)
    }

    /// Anything else is a failure the user can retry — a 500, a dropped connection, an
    /// expired token. Reporting these as `.stale` would refresh the list and quietly
    /// discard a resolution that was never refused.
    func test_resolveConflict_serverError_reportsFailed_notStale() async {
        PathMockURLProtocol.responses[resolvePath] = (500, Data(#"{"error":"boom"}"#.utf8))

        let outcome = await makeService().resolveConflict(conflict(), chosenPosition: 828)

        XCTAssertEqual(outcome, .failed)
    }

    /// The local write is the user's statement about their own device and survives a
    /// server refusal. Making the write conditional on the server would also break
    /// resolving offline, which works today.
    func test_resolveConflict_staleRow_stillRecordsTheChoiceLocally() async {
        PathMockURLProtocol.responses[resolvePath] = (409, Self.staleBody)
        let service = makeService()

        _ = await service.resolveConflict(conflict(), chosenPosition: 828)

        XCTAssertEqual(service.getLatestAction(for: "guid-stale-1")?.position, 828,
                       "a refused server write discarded the user's own device position too")
    }

    /// The authoritative write is the one that decides, and it must still be
    /// attempted after the report — a `.landed` that never called it would be a lie.
    func test_resolveConflict_makesTheAuthoritativeWrite() async {
        _ = await makeService().resolveConflict(conflict(), chosenPosition: 828)

        XCTAssertTrue(PathMockURLProtocol.requestedPaths.contains(resolvePath),
                      "requested: \(PathMockURLProtocol.requestedPaths)")
    }

    // MARK: - A conflict the server recorded resolves by naming a side

    // The explicit-position shape `{episodeUrl, podcastUrl, position, duration}` is, by
    // design, an unconditional authoritative write that consults no row. The
    // server's revalidation, its `conflict_stale` 409 and its compare-and-set all live in
    // the OTHER branch of the server's resolve handler — the one `{episodeUrl, resolution}`
    // reaches. So on the explicit shape none of the stale handling above could ever fire,
    // and a sheet left open wrote its snapshot over newer progress on every device.

    private let playbackSyncPath = "/api/yourpods/playback/sync"
    private let readBackPath = "/api/yourpods/playback/current"
    private let recordedAudioUrl = "https://cdn.example.com/recorded-ep1.mp3"

    /// A row from `GET /sync-conflicts`: authored by `deviceId`, local 828, server 2167.
    private func recordedConflict(deviceId: String? = "yourpods-iPad-99887766") -> SyncConflict {
        SyncConflict(
            episodeGuid: "guid-recorded-1",
            episodeTitle: "Episode One",
            podcastTitle: "Test Show",
            podcastUrl: "https://feeds.example.com/show.xml",
            artworkUrl: nil,
            audioUrl: recordedAudioUrl,
            localPosition: 828,
            serverPosition: 2167,
            serverTimestamp: 0,
            totalDuration: 3600,
            occurrenceCount: 1,
            deviceId: deviceId,
            isServerOriginated: true
        )
    }

    /// `GET /playback/current?episodeUrl=` — what the server holds after the resolve.
    private func readBack(position: Double) -> Data {
        Data("""
        {"state":{"podcastUrl":"https://feeds.example.com/show.xml","episodeUrl":"\(recordedAudioUrl)",\
        "positionSec":\(position),"durationSec":3600,"completed":false,"version":12}}
        """.utf8)
    }

    private func sentResolveBody(file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let bodies = PathMockURLProtocol.bodies.filter { $0.path == resolvePath }
        XCTAssertEqual(bodies.count, 1, "expected exactly one resolve request", file: file, line: line)
        let data = try XCTUnwrap(bodies.first?.data, "no resolve body captured", file: file, line: line)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any],
                             "resolve body is not a JSON object", file: file, line: line)
    }

    /// The wire, pinned: exactly `episodeUrl` + `resolution`, camelCase (the handler's
    /// `decodeResolveBody` reads `episodeUrl`/`episode_url` and `resolution`). No
    /// `position`: its presence is what selects the unconditional branch server-side.
    func test_recordedConflict_sendsOnlyEpisodeUrlAndResolution() async throws {
        for side in [ConflictSide.local, .server] {
            resetMock()
            _ = await makeService().resolveRecordedConflict(recordedConflict(), side: side)

            let body = try sentResolveBody()
            XCTAssertEqual(Set(body.keys), ["episodeUrl", "resolution"],
                           "\(side): a position on this request turns it back into the unconditional write")
            XCTAssertEqual(body["episodeUrl"] as? String, recordedAudioUrl, "\(side)")
            XCTAssertEqual(body["resolution"] as? String, side.rawValue, "\(side)")
        }
    }

    /// "local" means the row's `localPosition` — the side its AUTHOR asserted — not this
    /// install. The sheet's left button shows `localPosition` whoever wrote it ("This
    /// Device", "Other Device" or "YourPods"), so it must name "local" in every case, and
    /// the right button "server" in every case. Mapping by `deviceId` ("local only when it
    /// is me") would write the side the user did NOT tap, authoritatively, everywhere.
    func test_eachButton_namesTheRowsOwnSide_whoeverAuthoredTheRow() async throws {
        let rows: [(name: String, deviceId: String?)] = [
            ("this install's row", InstallIdentity.installId),
            ("another device's row", "yourpods-iPad-99887766"),
            ("a bridge row", nil),
        ]
        let buttons: [(button: ConflictResolution, wire: String)] = [
            (.device, "local"),
            (.server, "server"),
        ]
        for row in rows {
            for b in buttons {
                resetMock()
                _ = await makeService().resolveRecordedConflict(
                    recordedConflict(deviceId: row.deviceId), side: b.button.wireSide)

                XCTAssertEqual(try sentResolveBody()["resolution"] as? String, b.wire,
                               "\(row.name), \(b.button) button")
            }
        }
    }

    /// The server decides against live state, so nothing may be reported first. The old
    /// order pushed the chosen snapshot through `/playback/sync` with a fresh event time
    /// BEFORE the resolve — making a stale snapshot durable before revalidation ran, and
    /// converging the row so the resolve itself answered 409.
    func test_recordedConflict_resolvesBeforeReportingAnyPosition() async {
        PathMockURLProtocol.responses[readBackPath] = (200, readBack(position: 2167))

        _ = await makeService().resolveRecordedConflict(recordedConflict(), side: .server)

        let paths = PathMockURLProtocol.requestedPaths
        let resolveIndex = paths.firstIndex(of: resolvePath)
        XCTAssertNotNil(resolveIndex, "requested: \(paths)")
        if let resolveIndex, let pushIndex = paths.firstIndex(of: playbackSyncPath) {
            XCTAssertLessThan(resolveIndex, pushIndex,
                              "a position was reported before the server decided: \(paths)")
        }
    }

    /// `409 conflict_stale`: the server refused the snapshot. Nothing local may move —
    /// writing the snapshot locally queues it for the next push with a fresh event time,
    /// which is the server's durable-overwrite gap reached from the client.
    func test_recordedConflict_staleRow_reportsStale_andAppliesNothing() async {
        PathMockURLProtocol.responses[resolvePath] = (409, Self.staleBody)
        let service = makeService()

        let outcome = await service.resolveRecordedConflict(recordedConflict(), side: .server)

        XCTAssertEqual(outcome, .stale)
        XCTAssertNil(service.getLatestAction(for: "guid-recorded-1"),
                     "a refused snapshot was written locally anyway")
        XCTAssertFalse(PathMockURLProtocol.requestedPaths.contains(playbackSyncPath),
                       "a refused snapshot was pushed anyway: \(PathMockURLProtocol.requestedPaths)")
    }

    /// `404` on this shape means no row is pending any more — another device answered it,
    /// or the prune removed it. Same answer as stale: re-read the list, move nothing.
    func test_recordedConflict_noPendingRow_isRefreshed_notReportedAsAFailure() async {
        PathMockURLProtocol.responses[resolvePath] =
            (404, Data(#"{"error":"no pending conflict for that episode"}"#.utf8))
        let service = makeService()

        let outcome = await service.resolveRecordedConflict(recordedConflict(), side: .local)

        XCTAssertEqual(outcome, .stale)
        XCTAssertNil(service.getLatestAction(for: "guid-recorded-1"))
    }

    func test_recordedConflict_serverError_reportsFailed_andAppliesNothing() async {
        PathMockURLProtocol.responses[resolvePath] = (500, Data(#"{"error":"boom"}"#.utf8))
        let service = makeService()

        let outcome = await service.resolveRecordedConflict(recordedConflict(), side: .server)

        XCTAssertEqual(outcome, .failed)
        XCTAssertNil(service.getLatestAction(for: "guid-recorded-1"))
    }

    /// The 2xx body is `{"message":"conflict resolved"}` — no position. For "server" the
    /// handler writes the LIVE server position (the prune restamps it), which moves on
    /// whenever another device keeps playing: the sheet showed 2167, the server wrote
    /// 2290. So the landed position is read back, and that is what is applied — never the
    /// number on the button.
    func test_recordedConflict_landed_appliesWhatTheServerHolds_notTheSnapshot() async throws {
        PathMockURLProtocol.responses[readBackPath] = (200, readBack(position: 2290))
        let service = makeService()

        let outcome = await service.resolveRecordedConflict(recordedConflict(), side: .server)

        XCTAssertEqual(outcome, .landed(position: 2290))
        XCTAssertEqual(service.getLatestAction(for: "guid-recorded-1")?.position, 2290)

        let readURL = try XCTUnwrap(PathMockURLProtocol.requestedURLs.first { $0.path == readBackPath },
                                    "the landed position was never read back")
        let query = URLComponents(url: readURL, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first { $0.name == "episodeUrl" }?.value, recordedAudioUrl,
                       "an unscoped /playback/current returns the newest-unfinished FALLBACK row")
    }

    /// EDGE: the resolve landed but the read-back failed. Nothing is known about what the
    /// server holds, so nothing is applied — seeking to the snapshot is the one thing
    /// known to be wrong (web does the same: no read, no seek). The next sync pulls the
    /// resolved row, which carries a fresh event time and a bumped version.
    func test_EDGE_recordedConflict_landedButReadBackFails_appliesNothing() async {
        let readBacks: [(name: String, response: (Int, Data))] = [
            ("500", (500, Data(#"{"error":"boom"}"#.utf8))),
            ("no row", (200, Data(#"{"state":null}"#.utf8))),
        ]
        for c in readBacks {
            resetMock()
            PathMockURLProtocol.responses[readBackPath] = c.response
            let service = makeService()

            let outcome = await service.resolveRecordedConflict(recordedConflict(), side: .server)

            XCTAssertEqual(outcome, .landed(position: nil), c.name)
            XCTAssertNil(service.getLatestAction(for: "guid-recorded-1"), c.name)
        }
    }

    // MARK: - The sheet's resolve flow, run through PlayerManager

    private let conflictsPath = "/api/yourpods/sync-conflicts"
    private static let noConflictsBody = Data(#"{"conflicts":[],"urlRewrites":[],"total":0}"#.utf8)

    /// A `PlayerManager` and `PodcastManager` wired the way the app wires them, both talking to `client`, with the launch
    /// pull finished. Call it BEFORE a test sets its responses: the pull's requests are in the mock's log afterwards, so a
    /// test that reads the log calls `resetMock()` once the world exists.
    private func makeSheetWorld() async -> PlayerManager {
        let player = PlayerManager(audioManager: AudioManager())
        let podcast = PodcastManager(modelContext: context)
        player.podcastManager = podcast
        podcast.playerManager = player
        player.playbackBaselines = PlaybackBaselineStore(
            fileURL: tempDir.appendingPathComponent("baselines-\(UUID().uuidString).json"))
        podcast.setSyncClient(client, deviceId: "test-device")
        await player.playbackSyncTask?.value
        return player
    }

    /// A resolve the server answered, with a landing or a "gone, re-read the list", takes the row off the sheet. A failed one
    /// puts it back (the failed-resolve tests below), so this pin is what keeps that fix from over-correcting.
    func test_sheet_aLandedOrStaleResolveRemovesTheRow() async {
        let player = await makeSheetWorld()
        let rows: [(name: String, row: SyncConflict, resolution: ConflictResolution, responses: [String: (Int, Data)])] = [
            ("detected, landed", conflict(), .device, [:]),
            ("detected, stale", conflict(), .device, [resolvePath: (409, Self.staleBody)]),
            ("recorded, landed", recordedConflict(), .server,
             [resolvePath: (200, Data("{}".utf8)), readBackPath: (200, readBack(position: 2290))]),
            ("recorded, stale 409", recordedConflict(), .server, [resolvePath: (409, Self.staleBody)]),
            ("recorded, 404", recordedConflict(), .device, [resolvePath: (404, Data(#"{"error":"no pending conflict"}"#.utf8))]),
        ]
        for c in rows {
            resetMock()
            PathMockURLProtocol.responses = c.responses
            PathMockURLProtocol.responses[conflictsPath] = (200, Self.noConflictsBody)
            player.pendingConflicts = [c.row]

            await player.resolveConflictFromSheet(c.row, resolution: c.resolution).value

            XCTAssertTrue(player.pendingConflicts.isEmpty, c.name)
            XCTAssertTrue(PathMockURLProtocol.requestedPaths.contains(resolvePath),
                          "\(c.name): the resolve was never sent: \(PathMockURLProtocol.requestedPaths)")
        }
    }

    /// Resolve All answers the rows this device detected first and the rows the server recorded second, in one task, and
    /// re-reads the list once for the whole batch however many rows came back stale. The rows are handed over recorded-first
    /// on purpose: the order is the flow's, not the list's.
    func test_sheet_resolveAll_answersDetectedRowsBeforeRecordedOnes_andRefreshesOnceAfterStale() async throws {
        let player = await makeSheetWorld()
        resetMock()
        PathMockURLProtocol.queuedResponses[resolvePath] = [(409, Self.staleBody), (409, Self.staleBody)]
        PathMockURLProtocol.responses[conflictsPath] = (200, Self.noConflictsBody)
        player.pendingConflicts = [recordedConflict(), conflict()]

        await player.resolveAllConflictsFromSheet(resolution: .server).value

        XCTAssertTrue(player.pendingConflicts.isEmpty, "every row leaves the sheet, and the empty re-read brings none back")
        let shapes = try PathMockURLProtocol.bodies.filter { $0.path == resolvePath }.map { sent -> String in
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.data) as? [String: Any], "resolve body is not an object")
            return body["resolution"] == nil ? "by position" : "by side"
        }
        XCTAssertEqual(shapes, ["by position", "by side"], "the detected row is answered before the recorded one")
        XCTAssertEqual(PathMockURLProtocol.requestedPaths.filter { $0 == conflictsPath }.count, 1,
                       "one re-read for the batch: \(PathMockURLProtocol.requestedPaths)")
    }

    // MARK: - A failed resolve comes back to the sheet

    // Only `.landed` and `.stale` may take a row off the sheet. A failure (a 500, a dropped connection, an expired token) is
    // one the user can retry, and the sheet is the only place they can: a conflict this device detected has no server row
    // and is never asked about again (`askedReconcileRows`), and a recorded row would wait for the next sync's pull.

    private static let boomBody = Data(#"{"error":"boom"}"#.utf8)

    /// Resolves `row` from the sheet against a resolve that answers 500, and returns the ids left on the sheet.
    private func idsLeftAfterAFailedResolve(of row: SyncConflict, resolution: ConflictResolution, player: PlayerManager,
                                            file: StaticString = #filePath, line: UInt = #line) async -> [String] {
        resetMock()
        PathMockURLProtocol.responses[resolvePath] = (500, Self.boomBody)
        PathMockURLProtocol.responses[conflictsPath] = (200, Self.noConflictsBody)
        player.pendingConflicts = [row]

        await player.resolveConflictFromSheet(row, resolution: resolution).value

        XCTAssertTrue(PathMockURLProtocol.requestedPaths.contains(resolvePath),
                      "the resolve was never sent: \(PathMockURLProtocol.requestedPaths)", file: file, line: line)
        return player.pendingConflicts.map(\.id)
    }

    /// The shape of an Option A ask: this device raised it, no server row backs it. Nothing else would ever re-raise it.
    func test_sheet_aFailedResolveOfAConflictThisDeviceDetected_putsTheRowBack() async {
        let player = await makeSheetWorld()
        let row = conflict()

        let left = await idsLeftAfterAFailedResolve(of: row, resolution: .device, player: player)

        XCTAssertEqual(left, [row.id], "a resolve that failed took the row off the sheet, with nothing left to retry from")
    }

    /// The server still holds this row pending; without the put-back it reappears only at the next sync's pull.
    func test_sheet_aFailedResolveOfARecordedConflict_putsTheRowBack() async {
        let player = await makeSheetWorld()
        let row = recordedConflict()

        let left = await idsLeftAfterAFailedResolve(of: row, resolution: .server, player: player)

        XCTAssertEqual(left, [row.id], "a resolve that failed took the row off the sheet, with nothing left to retry from")
    }

    /// Resolve All answers the detected row first and the recorded row second (the order the flow keeps), so the queued
    /// answers pick which row fails. Only the failed one comes back, and a stale row's re-read in the same batch does not
    /// wipe it.
    func test_sheet_resolveAllPutsBackOnlyTheRowsWhoseResolveFailed() async {
        let player = await makeSheetWorld()
        let landed = Data("{}".utf8)
        let rows: [(name: String, answers: [(Int, Data)], expected: [String])] = [
            ("the detected row failed", [(500, Self.boomBody), (200, landed)], ["guid-stale-1"]),
            ("the recorded row failed", [(200, landed), (500, Self.boomBody)], ["guid-recorded-1"]),
            ("one stale, one failed", [(409, Self.staleBody), (500, Self.boomBody)], ["guid-recorded-1"]),
        ]
        for c in rows {
            resetMock()
            PathMockURLProtocol.queuedResponses[resolvePath] = c.answers
            PathMockURLProtocol.responses[readBackPath] = (200, readBack(position: 2290))
            PathMockURLProtocol.responses[conflictsPath] = (200, Self.noConflictsBody)
            player.pendingConflicts = [conflict(), recordedConflict()]

            await player.resolveAllConflictsFromSheet(resolution: .server).value

            XCTAssertEqual(PathMockURLProtocol.requestedPaths.filter { $0 == resolvePath }.count, 2,
                           "\(c.name): both rows must be answered: \(PathMockURLProtocol.requestedPaths)")
            XCTAssertEqual(player.pendingConflicts.map(\.id), c.expected, c.name)
        }
    }

    /// EDGE: "Always use this choice" stores Server Wins or Device Wins, and that strategy gates *unprompted* delivery. A
    /// failed resolve is not unprompted: the user just answered this row, and putting it back is its only retry.
    func test_EDGE_sheet_aFailedResolveComesBackEvenUnderARememberedStrategy() async throws {
        let player = await makeSheetWorld()
        let suite = "ConflictStaleResolveTests.remembered-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.syncConflictStrategy = ConflictResolution.server.standingStrategy
        player.settingsManager = settings

        for (name, row) in [("detected", conflict()), ("recorded", recordedConflict())] {
            let left = await idsLeftAfterAFailedResolve(of: row, resolution: .server, player: player)

            XCTAssertEqual(left, [row.id], "\(name): the remembered strategy kept a failed row off the sheet")
        }
        player.settingsManager = nil
    }

    // MARK: - A CAS prompt shows as the server's conflict row

    // A ladder (d) prompt on `POST /playback/sync` has a server twin: the refusal files a `sync_conflicts` row. The sheet
    // resolves that row by naming a side, with the server's revalidation behind it, instead
    // of writing the snapshot it showed unconditionally. Only a prompt with no twin keeps the explicit-position row: the
    // server's best-effort upsert failed, or its list could not be read.

    /// The refusal: the server holds 2167 at version 12, not playing.
    private func casRefusalBody() -> Data {
        Data("""
        {"count":0,"accepted":[],"conflicts":[{"episodeUrl":"\(recordedAudioUrl)",\
        "server":{"positionSec":2167,"completed":false,"nowPlaying":false,"version":12}}]}
        """.utf8)
    }

    /// `GET /sync-conflicts` holding the row the refusal filed: this install's 828 against the server's 2167.
    private func filedTwinBody() -> Data {
        Data("""
        {"conflicts":[{"episodeUrl":"\(recordedAudioUrl)","episodeGuid":"guid-recorded-1",\
        "podcastUrl":"https://feeds.example.com/show.xml","localPosition":828,"serverPosition":2167,"duration":3600,\
        "deviceId":"\(InstallIdentity.installId)","occurrenceCount":1,"updatedAt":"2026-10-29T12:00:00Z"}],\
        "urlRewrites":[],"total":1}
        """.utf8)
    }

    /// Pushes the recorded episode at 828, not playing, against a baseline of version 5. The server refuses it at 2167,
    /// which `.ask` (the default: the world has no settings) turns into a ladder (d) prompt. Returns the row it raised.
    private func raiseCASPrompt(player: PlayerManager,
                                file: StaticString = #filePath, line: UInt = #line) async throws -> SyncConflict {
        player.playbackBaselines.recordAgreement(episodeUrl: recordedAudioUrl, version: 5, completed: false)
        PathMockURLProtocol.responses[playbackSyncPath] = (200, casRefusalBody())
        let item = QueueItem(
            id: "guid-recorded-1", title: "Episode One", podcastTitle: "Test Show", audioUrl: recordedAudioUrl,
            artworkUrl: nil, durationSeconds: 3600, positionSeconds: 828,
            podcastUrl: "https://feeds.example.com/show.xml", pubDate: nil)

        await player.pushPlaybackWithCAS(
            item: item, positionSec: 828, nowPlaying: false, completed: false, client: client,
            eventTime: Date(timeIntervalSince1970: 1_700_000_000), attempt: 1)

        XCTAssertEqual(player.pendingConflicts.count, 1, "one prompt, one row", file: file, line: line)
        return try XCTUnwrap(player.pendingConflicts.first, "the divergence never reached the sheet", file: file, line: line)
    }

    /// A prompt the server filed no row for: the row this device raised, resolved by the positions it shows. The list
    /// must have been asked first, or the row says nothing about whether a twin exists.
    private func assertExplicitPositionRow(_ row: SyncConflict, _ name: String = "",
                                           file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(PathMockURLProtocol.requestedPaths.contains(conflictsPath),
                      "\(name): the server's conflict list was never read: \(PathMockURLProtocol.requestedPaths)",
                      file: file, line: line)
        XCTAssertFalse(row.isServerOriginated, "\(name): no server row backs this prompt", file: file, line: line)
        XCTAssertEqual(row.localPosition, 828, name, file: file, line: line)
        XCTAssertEqual(row.serverPosition, 2167, name, file: file, line: line)
    }

    /// The prompt reaches the sheet AS the row the server filed, labelled by its author (this install), and the sheet's
    /// "This Device" answer names the row's side instead of sending its snapshot.
    func test_Scenario_casPrompt_theServerFiled_reachesTheSheetAsThatRow_andResolvesBySide() async throws {
        let player = await makeSheetWorld()
        resetMock()
        PathMockURLProtocol.responses[conflictsPath] = (200, filedTwinBody())

        let row = try await raiseCASPrompt(player: player)

        XCTAssertTrue(row.isServerOriginated, "the server holds a row for this prompt, so the sheet must resolve it by side")
        XCTAssertEqual(row.deviceId, InstallIdentity.installId, "the row's author is this install: \"This Device\"")
        XCTAssertEqual(row.episodeGuid, "guid-recorded-1", "keyed by the pushed item, so a seek finds the loaded episode")

        resetMock()
        PathMockURLProtocol.responses[readBackPath] = (200, readBack(position: 828))
        await player.resolveConflictFromSheet(row, resolution: .device).value

        let body = try sentResolveBody()
        XCTAssertEqual(Set(body.keys), ["episodeUrl", "resolution"],
                       "a position on this request is the unconditional write that consults no row")
        XCTAssertEqual(body["episodeUrl"] as? String, recordedAudioUrl)
        XCTAssertEqual(body["resolution"] as? String, "local")
    }

    /// The server's best-effort upsert can fail, and then nothing names a side: answering by side would 404, refresh, and
    /// lose the row with nothing written, while the next push re-prompts.
    func test_casPrompt_theServerFiledNothing_keepsTheExplicitPositionRow() async throws {
        let player = await makeSheetWorld()
        resetMock()
        PathMockURLProtocol.responses[conflictsPath] = (200, Self.noConflictsBody)

        let row = try await raiseCASPrompt(player: player)

        assertExplicitPositionRow(row)
    }

    /// EDGE: a list that cannot be read says nothing about a twin: a 5xx, an unexpected status, or a body that does not
    /// decode. The prompt keeps the row this device raised. `GET /sync-conflicts` is a Sync-tier route on the server, so a Sync-tier account gets no 402 from it today; the 402 row is defensive, for a
    /// route that is ever Pro-gated.
    func test_EDGE_casPrompt_theConflictListCannotBeRead_keepsTheExplicitPositionRow() async throws {
        let player = await makeSheetWorld()
        let answers: [(name: String, response: (Int, Data))] = [
            ("500", (500, Self.boomBody)),
            ("an unexpected 402 (if the route is ever Pro-gated)", (402, Data(#"{"error":"pro required"}"#.utf8))),
            ("undecodable", (200, Data("{}".utf8))),
        ]
        for c in answers {
            resetMock()
            player.pendingConflicts = []
            PathMockURLProtocol.responses[conflictsPath] = c.response

            let row = try await raiseCASPrompt(player: player)

            assertExplicitPositionRow(row, c.name)
        }
    }
}

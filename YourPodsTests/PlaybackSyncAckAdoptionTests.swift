import XCTest
import SwiftData
@testable import YourPods

/// The sync contract: `accepted[]` reports what the row holds AFTER the write, and since a server update
/// that includes `positionSec`. "A client whose pushed position differs from the ack's adopts the
/// ack's position and records the episode clean." The server keeps the stored position when a versioned push is
/// strictly older than the row by event time, accepts it anyway, and bumps the version: a client that records
/// agreement at that version while keeping its own, different position keeps re-pushing it, and the split stays open
/// silently.
@MainActor
final class PlaybackSyncAckAdoptionTests: XCTestCase {

    // MARK: - The shape: the contract's own example, through the real client method

    private final class MockURLProtocol: URLProtocol {
        // Concurrency-safety: written on the main actor before the request starts and read by URLSession's loading
        // thread only while it is in flight. Tests in this class run serially.
        nonisolated(unsafe) static var responseBody = Data()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    /// No `playback-sync-response` fixture existed on the server when this was written, so the
    /// canonical shape was the example in the sync contract. One has since; it is vendored as
    /// `Fixtures/playback-sync-response.json` and decoded by `PlaybackCASWireTests`. The contract's own example stays here,
    /// copied verbatim below from the sync contract's playback reconciliation wire
    /// example (the `episodeUrl` ellipsis is the contract's own placeholder).
    private static let contractExample = """
    {
      "message": "synced",
      "count": 49,
      "accepted": [{ "episodeUrl": "…", "version": 8, "completed": false, "positionSec": 2167.4 }],
      "conflicts": [{ "episodeUrl": "…",
                      "server": { "positionSec": 2167.4, "completed": false,
                                  "nowPlaying": true, "version": 12 } }]
    }
    """

    private func decodeThroughTheClient(_ body: String) async throws -> ProPlaybackSyncResponse? {
        MockURLProtocol.responseBody = Data(body.utf8)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                       session: URLSession(configuration: config))
        return try await client.syncPlayback(
            podcastUrl: "https://example.com/feed.xml", episodeUrl: "…", episodeGuid: "g", positionSec: 100,
            durationSec: 3600, nowPlaying: false, completed: false, deviceId: "d",
            clientUpdatedAt: Date(timeIntervalSince1970: 1_700_000_000), baseVersion: 7, metadata: nil)
    }

    func test_theContractExample_decodesThroughTheClient_withTheAcksPosition() async throws {
        let decoded = try await decodeThroughTheClient(Self.contractExample)
        let response = try XCTUnwrap(decoded)

        XCTAssertEqual(response.count, 49)
        let ack = try XCTUnwrap(response.accepted.first)
        XCTAssertEqual(ack.episodeUrl, "…", "echoed byte for byte")
        XCTAssertEqual(ack.version, 8)
        XCTAssertEqual(ack.completed, false)
        XCTAssertEqual(try XCTUnwrap(ack.positionSec), 2167.4, accuracy: 0.0001)
        XCTAssertEqual(response.conflicts.first?.server.version, 12, "the conflicts half of the same example still decodes")
    }

    /// Absent means "no opinion", never zero: a server that predates the field (or a gPodder-written row) sends none.
    func test_anAckWithoutPositionSec_decodesAsNoOpinion() async throws {
        let body = #"{"message":"synced","count":1,"accepted":[{"episodeUrl":"e","version":3}],"conflicts":[]}"#
        let decoded = try await decodeThroughTheClient(body)
        let response = try XCTUnwrap(decoded)
        XCTAssertNil(response.accepted.first?.positionSec)
        XCTAssertNil(response.accepted.first?.completed)
        XCTAssertNil(response.accepted.first?.nowPlaying, "the deployed server sends no nowPlaying in accepted[]")
    }

    /// An ack reports the row's `now_playing` after the write. For a stop, `true` means a newer claim kept it
    /// out, which is final (`PlaybackCASWiringTests` pins what the outbox does with it).
    func test_anAcksNowPlaying_decodesThroughTheClient() async throws {
        let body = #"{"message":"synced","count":1,"accepted":[{"episodeUrl":"e","version":3,"nowPlaying":true}],"conflicts":[]}"#
        let decoded = try await decodeThroughTheClient(body)
        let response = try XCTUnwrap(decoded)
        XCTAssertEqual(response.accepted.first?.nowPlaying, true)
    }

    // MARK: - What the coordinator does with it (pure)

    private func response(positionSec: Double?, version: Int64 = 9, completed: Bool? = false) -> ProPlaybackSyncResponse {
        ProPlaybackSyncResponse(count: 1,
                                accepted: [.init(episodeUrl: "e1", version: version, completed: completed, positionSec: positionSec)],
                                conflicts: [])
    }

    private func apply(_ response: ProPlaybackSyncResponse, pushed: PlaybackSnapshot?,
                       store: PlaybackBaselineStore) -> PlaybackSyncCoordinator.Outcome {
        PlaybackSyncCoordinator.apply(
            response: response, pushed: pushed.map { ["e1": $0] } ?? [:], strategy: .deviceWins, store: store, attempt: 1,
            pushedVersioned: true)
    }

    private func makeStore() -> PlaybackBaselineStore {
        PlaybackBaselineStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("ack-adopt-\(UUID().uuidString).json"))
    }

    /// The failure: this device pushed 828, the server kept 2167.4 (a newer reading from another device) and said so.
    /// The ack is an adopt, not an agreement: the baseline moves only once the adopt actually lands.
    func test_aDifferentAckPosition_isAnAdopt_andDoesNotRecordAgreementYet() {
        let store = makeStore()
        let outcome = apply(response(positionSec: 2167.4),
                            pushed: PlaybackSnapshot(positionSec: 828, completed: false, nowPlaying: false), store: store)

        XCTAssertEqual(outcome.adopts, [.init(episodeUrl: "e1", position: 2167.4, completed: false, version: 9)])
        XCTAssertNil(store.baseline(for: "e1"),
                     "recording agreement at v9 while keeping 828 is the silent split this finding is about")
    }

    /// Within the reconcile gap (the ladder's 5 s position tolerance) the two sides agree: ordinary agreement.
    func test_aCloseAckPosition_orNoOpinion_orNoPushedPosition_isOrdinaryAgreement() {
        let tolerance = PlaybackReconciler.positionToleranceSeconds
        let cases: [(name: String, ack: Double?, pushed: Double?)] = [
            ("equal", 828, 828),
            ("inside the gap", 828 + tolerance, 828),
            ("inside the gap, below", 828 - tolerance, 828),
            ("absent: no opinion", nil, 828),
            ("this push asserted no position", 2167.4, nil),
        ]
        for c in cases {
            let store = makeStore()
            let outcome = apply(response(positionSec: c.ack, completed: true),
                                pushed: PlaybackSnapshot(positionSec: c.pushed, completed: false, nowPlaying: false),
                                store: store)
            XCTAssertTrue(outcome.adopts.isEmpty, c.name)
            XCTAssertEqual(store.baseline(for: "e1"), PlaybackBaseline(syncedVersion: 9, syncedCompleted: true), c.name)
        }
    }

    // MARK: - Only a versioned push's ack can move the playhead (sync-3b)

    /// The ack's `positionSec` is the row's value after the write, and it can differ from what was pushed for a reason
    /// that is not "another device moved on". On the versionless arm (upsertPlaybackStateMerging) the position is
    /// GREATEST(stored, pushed) when the push is strictly older than the row, or when it says nowPlaying:false against a row
    /// that is still now_playing: every versionless PAUSE after our own play ticks. The ack then carries a HIGHER position
    /// (the user scrubbed back while playing and paused before a tick carried the new position; or another device's playing
    /// row is further ahead). Adopting that would throw the playhead forward past the user's scrub.
    /// Only a versioned push (a baseVersion, accepted) gets the contract's "adopt the ack": an older stamp keeps the stored
    /// position there deliberately, and otherwise the server writes verbatim.
    func test_aVersionlessPushAckedAtAHigherPosition_isNotAnAdopt_andRecordsAgreementAsBefore() {
        let store = makeStore()
        let outcome = PlaybackSyncCoordinator.apply(
            response: response(positionSec: 900),
            pushed: ["e1": PlaybackSnapshot(positionSec: 600, completed: false, nowPlaying: false)],
            strategy: .deviceWins, store: store, attempt: 1, pushedVersioned: false)

        XCTAssertTrue(outcome.adopts.isEmpty, "the playhead stays where the user left it")
        XCTAssertEqual(store.baseline(for: "e1"), PlaybackBaseline(syncedVersion: 9, syncedCompleted: false),
                       "and the ack is recorded as it was before sync-3")
    }

    /// The control: the same ack for a versioned push IS an adopt (sync-3's behaviour, unchanged).
    func test_aVersionedPushAckedAtADifferentPosition_isAnAdopt() {
        let outcome = PlaybackSyncCoordinator.apply(
            response: response(positionSec: 900),
            pushed: ["e1": PlaybackSnapshot(positionSec: 600, completed: false, nowPlaying: false)],
            strategy: .deviceWins, store: makeStore(), attempt: 1, pushedVersioned: true)

        XCTAssertEqual(outcome.adopts, [.init(episodeUrl: "e1", position: 900, completed: false, version: 9)])
    }

    /// The adopt is part of the contract ("not optional"), so it does
    /// not consult `syncConflictStrategy`: under `deviceWins` too, a versioned push whose row kept a newer position adopts
    /// that position. This is the one deliberate exception to the strategy deciding a conflict. Gating it on the
    /// strategy would reopen the silent split `test_aDifferentAckPosition_isAnAdopt_andDoesNotRecordAgreementYet` describes.
    func test_casAck_adoptsServerPosition_underDeviceWins_perContract() {
        for strategy in SyncStrategy.allCases {
            let outcome = PlaybackSyncCoordinator.apply(
                response: response(positionSec: 900),
                pushed: ["e1": PlaybackSnapshot(positionSec: 600, completed: false, nowPlaying: false)],
                strategy: strategy, store: makeStore(), attempt: 1, pushedVersioned: true)
            XCTAssertEqual(outcome.adopts, [.init(episodeUrl: "e1", position: 900, completed: false, version: 9)], "\(strategy)")
        }
    }

    /// An ack for a push that omitted `positionSec` echoes the stored position; it is never news, on either arm.
    func test_aPushThatOmittedItsPosition_neverTriggersAnAdopt() {
        for versioned in [true, false] {
            let outcome = PlaybackSyncCoordinator.apply(
                response: response(positionSec: 900),
                pushed: ["e1": PlaybackSnapshot(positionSec: nil, completed: false, nowPlaying: false)],
                strategy: .deviceWins, store: makeStore(), attempt: 1, pushedVersioned: versioned)
            XCTAssertTrue(outcome.adopts.isEmpty, "versioned: \(versioned)")
        }
    }

    /// The one caller that applies an ack to the playhead, `pushPlaybackWithCAS`, always sends a baseVersion (the stored one,
    /// or the `0` sentinel) and says so. The versionless writers (the outbox flush, the completion drain) record versions
    /// from their acks and never reach `apply`.
    func test_theOnlyCallerOfApply_isTheVersionedPush() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let sources = root.appendingPathComponent("YourPods/YourPods")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var callers: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            if try String(contentsOf: url, encoding: .utf8).contains("PlaybackSyncCoordinator.apply(") {
                callers.append(url.lastPathComponent)
            }
        }
        XCTAssertEqual(callers, ["PlayerManager.swift"])
        let player = try String(contentsOf: sources.appendingPathComponent("State/PlayerManager.swift"), encoding: .utf8)
        XCTAssertTrue(player.contains("pushedVersioned: true"), "pushPlaybackWithCAS names that its push was versioned")
    }

    func test_justOutsideTheGap_isAnAdopt() {
        let just = 828 + PlaybackReconciler.positionToleranceSeconds + 0.5
        let outcome = apply(response(positionSec: just),
                            pushed: PlaybackSnapshot(positionSec: 828, completed: false, nowPlaying: false), store: makeStore())
        XCTAssertEqual(outcome.adopts.count, 1)
    }

    // MARK: - End to end through the push seam

    private var container: ModelContainer!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var podcastManager: PodcastManager!
    private var settingsManager: SettingsManager!
    private var store: PlaybackBaselineStore!
    private let epUrl = "https://cdn.example.com/ack-ep1.mp3"

    private func makeHarness() throws {
        clearAudioPersistenceDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        podcastManager = PodcastManager(modelContext: container.mainContext)
        settingsManager = SettingsManager()
        playerManager.podcastManager = podcastManager
        playerManager.settingsManager = settingsManager
        store = PlaybackBaselineStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("ack-adopt-e2e-\(UUID().uuidString).json"))
        playerManager.playbackBaselines = store
    }

    override func tearDown() async throws {
        clearAudioPersistenceDefaults()
        store = nil; settingsManager = nil; podcastManager = nil; playerManager = nil; audioManager = nil; container = nil
        try await super.tearDown()
    }

    private func loadPausedItem(position: Int) -> QueueItem {
        let item = QueueItem(id: "ack-guid", title: "Ack Episode", podcastTitle: "Ack Show", audioUrl: epUrl,
                             artworkUrl: nil, durationSeconds: 3600, positionSeconds: position,
                             podcastUrl: "https://example.com/feed.xml", pubDate: nil)
        audioManager.currentItem = item
        audioManager.currentPosition = Double(position)
        return item
    }

    private func push(_ item: QueueItem, client: CASMockSyncClient) async {
        await playerManager.pushPlaybackWithCAS(
            item: item, positionSec: Double(item.positionSeconds), nowPlaying: false, completed: false, client: client,
            eventTime: Date(timeIntervalSince1970: 1_700_000_000), attempt: 1)
    }

    /// A relaunched or offline-restored phone pushes its older reading; the server keeps the newer one and acks it. The
    /// paused phone takes the ack's position and only then records the version.
    func test_pushedOlderReading_pausedDevice_adoptsTheAcksPosition_andRecordsTheVersion() async throws {
        try makeHarness()
        let item = loadPausedItem(position: 828)
        let client = CASMockSyncClient()
        await client.setResponse(ProPlaybackSyncResponse(
            count: 1, accepted: [.init(episodeUrl: epUrl, version: 9, completed: false, positionSec: 2167.4)], conflicts: []))

        await push(item, client: client)

        XCTAssertEqual(audioManager.currentPosition, 2167.4, accuracy: 0.5, "the device moves to the row's position")
        XCTAssertEqual(store.baseline(for: epUrl), PlaybackBaseline(syncedVersion: 9, syncedCompleted: false),
                       "and records the agreement once it has")
    }

    /// `applyPlaybackAdopt` discards an adopt that no longer describes the loaded episode (the user moved on while
    /// the push was in flight) and defers while the device is playing or mid-transition (`AdoptedCompletionTests`
    /// pins both). Discarding is not agreeing: the baseline stays where it was, so the next push conflicts and goes
    /// through the ladder instead of agreeing to a position this device never took.
    func test_pushedOlderReading_forAnEpisodeThatIsNoLongerLoaded_recordsNoAgreement() async throws {
        try makeHarness()
        let pushed = loadPausedItem(position: 828)
        let other = QueueItem(id: "other-guid", title: "Other", podcastTitle: "Ack Show",
                              audioUrl: "https://cdn.example.com/some-other-episode.mp3", artworkUrl: nil,
                              durationSeconds: 3600, positionSeconds: 50,
                              podcastUrl: "https://example.com/feed.xml", pubDate: nil)
        audioManager.currentItem = other
        audioManager.currentPosition = 50
        let client = CASMockSyncClient()
        await client.setResponse(ProPlaybackSyncResponse(
            count: 1, accepted: [.init(episodeUrl: epUrl, version: 9, completed: false, positionSec: 2167.4)], conflicts: []))

        await push(pushed, client: client)

        XCTAssertEqual(audioManager.currentPosition, 50, accuracy: 0.5, "the other episode is untouched")
        XCTAssertNil(store.baseline(for: epUrl), "no agreement was reached")
    }

    /// Control: an ack that agrees with what was pushed records the version exactly as before.
    func test_ackThatAgrees_recordsTheVersion_andMovesNothing() async throws {
        try makeHarness()
        let item = loadPausedItem(position: 828)
        let client = CASMockSyncClient()
        await client.setResponse(ProPlaybackSyncResponse(
            count: 1, accepted: [.init(episodeUrl: epUrl, version: 9, completed: false, positionSec: 828)], conflicts: []))

        await push(item, client: client)

        XCTAssertEqual(audioManager.currentPosition, 828, accuracy: 0.5)
        XCTAssertEqual(store.baseline(for: epUrl), PlaybackBaseline(syncedVersion: 9, syncedCompleted: false))
    }
}

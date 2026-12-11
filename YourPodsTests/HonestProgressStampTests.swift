import XCTest
import SwiftData
@testable import YourPods

/// A paused device must not keep minting fresh-stamped `play` rows at a position that has
/// not changed.
///
/// Before this fix, the 5 s timer's `syncProgress()` had no pause guard: every sync interval
/// (60 s) a PAUSED YourPods filed a `play` at the paused position stamped `now`. That row
/// outranked another app's older-stamped finish — the finish was dropped as stale here, and
/// on Nextcloud YourPods re-asserted its stale position over it. `forceSyncProgress()` (pause,
/// backgrounding) did the same for an untouched restored item, and after the episode had
/// been marked played.
///
/// A paused position is still published once — a lock-screen, AirPods or CarPlay pause
/// never runs `recordPause`, so the paused tick is its only route — stamped at the pause.
@MainActor
final class HonestProgressStampTests: XCTestCase {

    private var container: ModelContainer!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var clock: SteppingClock!

    private let testProfileId = "test-honest-progress"
    private let feedUrl = "https://honest.example.com/feed"
    private let guid = "honest-ep"
    private let otherDevice = "antennapod-1"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
    }

    override func tearDown() async throws {
        tearDownWorld()
        clearTestDefaults()
        try await super.tearDown()
    }

    // MARK: - Fixture

    private func clearTestDefaults() {
        for key in ["activeProfileId", "subscriptionUrls_\(testProfileId)", "episodeActionMap",
                    "syncInterval", "syncConflictStrategy"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    /// Fresh world per row. The clock starts at T0 and only moves when a row says so.
    private func buildWorld() {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        clock = SteppingClock(Date(timeIntervalSince1970: 1_790_000_000))
        let clock = clock!
        audioManager = AudioManager(now: { clock.now })
        manager = PodcastManager(modelContext: container.mainContext)
        settingsManager = SettingsManager()
        settingsManager.syncInterval = 0
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.settingsManager = settingsManager
        audioManager.currentItem = QueueItem(
            id: guid, title: "Paused Episode", podcastTitle: "Honest Show",
            audioUrl: "https://honest.example.com/\(guid).mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 1200, podcastUrl: feedUrl, pubDate: nil)
        audioManager.currentPosition = 1200
        audioManager.currentDuration = 3600
    }

    private func tearDownWorld() {
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: testProfileId)
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        container = nil
    }

    private var newest: EpisodeAction? { manager.getLatestAction(for: guid) }

    private func seed(_ action: EpisodeAction) {
        UserDefaults.standard.set(try! JSONEncoder().encode([guid: action]), forKey: "episodeActionMap")
        manager.loadActionMap()
    }

    private func row(position: Int, total: Int?, at timestamp: Int, device: String?) -> EpisodeAction {
        EpisodeAction(podcast: feedUrl, episode: "https://honest.example.com/\(guid).mp3", guid: guid,
                      action: "play", timestamp: timestamp, position: position, started: 0,
                      total: total, device: device)
    }

    private var t0: Int { 1_790_000_000 }

    /// `syncProgress` files its row from a main-actor Task; let it run before asserting.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    // MARK: - Paused ticks

    func test_pausedTick_neverRestampsAnUnchangedPosition_orBuriesANewerForeignRow() async {
        struct Row {
            let name: String
            let setUp: @MainActor (HonestProgressStampTests) -> Void
            /// nil = no row may be filed.
            let expectedTimestamp: Int?
        }
        let rows: [Row] = [
            Row(name: "restored item, never touched this launch", setUp: { _ in }, expectedTimestamp: nil),
            Row(name: "EDGE: a foreign finish newer than our touch", setUp: { t in
                t.audioManager.seek(to: 1200)                       // touched where it was: stamped T0
                t.seed(t.row(position: 3600, total: 3600, at: t.t0 + 30, device: t.otherDevice))
            }, expectedTimestamp: nil),
            Row(name: "EDGE: played this launch, but nobody heard this position (a cold start before audio)", setUp: { t in
                t.audioManager.seek(to: 1200)
                t.audioManager.setPositionAwaitsObservationForTest(true)
            }, expectedTimestamp: nil),
            Row(name: "our own row already at this position", setUp: { t in
                t.audioManager.seek(to: 1200)
                t.seed(t.row(position: 1200, total: 3600, at: t.t0, device: InstallIdentity.installId))
            }, expectedTimestamp: nil),
            Row(name: "a seek that leaves a position the last row lacks is published once, stamped at the seek", setUp: { t in
                t.seed(t.row(position: 900, total: 3600, at: t.t0 - 600, device: InstallIdentity.installId))
                t.audioManager.seek(to: 1200)                       // touched where it was: stamped T0
                t.clock.advance(by: 300)                            // the tick comes later
            }, expectedTimestamp: 1_790_000_000),
            Row(name: "a foreign row OLDER than our seek does not block it", setUp: { t in
                t.seed(t.row(position: 400, total: 3600, at: t.t0 - 60, device: t.otherDevice))
                t.audioManager.seek(to: 1200)
                t.clock.advance(by: 300)
            }, expectedTimestamp: 1_790_000_000),
        ]

        for row in rows {
            tearDownWorld()
            clearTestDefaults()
            buildWorld()
            row.setUp(self)
            let before = newest

            playerManager.syncProgress()
            await settle()

            if let expected = row.expectedTimestamp {
                XCTAssertEqual(newest?.position, 1200, "[\(row.name)] the paused position is published")
                XCTAssertEqual(newest?.timestamp, expected, "[\(row.name)] stamped at the seek, not at the tick")
                XCTAssertEqual(newest?.device, InstallIdentity.installId, "[\(row.name)]")
                // …and exactly once.
                let published = newest
                clock.advance(by: 300)
                playerManager.syncProgress()
                await settle()
                XCTAssertEqual(newest?.timestamp, published?.timestamp, "[\(row.name)] a second paused tick re-stamps nothing")
            } else {
                XCTAssertEqual(newest?.timestamp, before?.timestamp, "[\(row.name)] no row may be filed — newest was \(String(describing: newest))")
                XCTAssertEqual(newest?.position, before?.position, "[\(row.name)]")
            }
        }
    }

    func test_playingTick_stillPublishesAtNow() async {
        buildWorld()
        audioManager.isPlaying = true

        playerManager.syncProgress()
        await settle()

        XCTAssertEqual(newest?.position, 1200)
        XCTAssertEqual(newest?.device, InstallIdentity.installId)
        XCTAssertNotNil(newest, "control: playback is published as today")
    }

    /// A playing tick before the engine has produced any audio (a cold start still buffering) would publish the restored
    /// snapshot stamped now. It files nothing until the playhead has been heard, and then publishes as usual.
    func test_playingTick_filesNoRow_untilThePositionWasHeard() async {
        // nil = no row may be filed. The tick runs before `syncProgress`, synchronously, as in the control above.
        let rows: [(name: String, heardAt: TimeInterval?, expectedPosition: Int?)] = [
            ("a cold start still buffering: nobody heard 1200 yet", nil, nil),
            ("control: the engine has produced audio since", 1260, 1260),
        ]
        for row in rows {
            tearDownWorld()
            clearTestDefaults()
            buildWorld()
            audioManager.isPlaying = true
            audioManager.setPositionAwaitsObservationForTest(true)
            if let heardAt = row.heardAt { audioManager.testablePlayerTick(heardAt) }
            let before = newest

            playerManager.syncProgress()
            await settle()

            if let expected = row.expectedPosition {
                XCTAssertEqual(newest?.position, expected, "[\(row.name)] once heard, the playing tick publishes")
                XCTAssertEqual(newest?.device, InstallIdentity.installId, "[\(row.name)]")
            } else {
                XCTAssertEqual(newest?.timestamp, before?.timestamp, "[\(row.name)] newest: \(String(describing: newest))")
                XCTAssertEqual(newest?.position, before?.position, "[\(row.name)]")
            }
        }
    }

    // MARK: - Pause / background flush

    func test_forceSyncProgress_filesNoRowAfterTheEpisodeWasMarkedPlayed_orForAnUntouchedItem() {
        let rows: [(name: String, setUp: @MainActor (HonestProgressStampTests) -> Void)] = [
            ("untouched restored item, backgrounded", { _ in }),
            ("played this launch, but nobody heard this position (a cold start before audio)", { t in
                t.audioManager.seek(to: 1200)
                t.audioManager.setPositionAwaitsObservationForTest(true)
            }),
            ("marked played — the completion is the last word", { t in
                t.audioManager.seek(to: 1200)
                var item = t.audioManager.currentItem!
                item.isPlayed = true
                t.audioManager.currentItem = item
                t.seed(t.row(position: 3600, total: 3600, at: t.t0, device: InstallIdentity.installId))
            }),
        ]
        for row in rows {
            tearDownWorld()
            clearTestDefaults()
            buildWorld()
            row.setUp(self)
            let before = newest

            playerManager.forceSyncProgress()

            XCTAssertEqual(newest?.timestamp, before?.timestamp, "[\(row.name)] newest: \(String(describing: newest))")
            XCTAssertEqual(newest?.position, before?.position, "[\(row.name)]")
        }
    }
}

/// A clock that moves only when told to.
private final class SteppingClock: @unchecked Sendable {
    private(set) var now: Date
    init(_ start: Date) { now = start }
    func advance(by seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

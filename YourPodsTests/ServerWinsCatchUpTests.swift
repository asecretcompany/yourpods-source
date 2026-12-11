import XCTest
import SwiftData
@testable import YourPods

/// Server Wins catch-up (`PlayerManager.syncPlaybackState`) — every profile.
///
/// When another device's position for the loaded episode is more than a few seconds ahead,
/// Server Wins catches up to it. Before this fix it did so with `seek(to:)`, which:
/// - jumped into the last seconds of an episode another app had FINISHED, so the episode
///   played a moment and then auto-advanced (the Nextcloud report: "plays a few seconds,
///   then skips");
/// - stamped the adopt with this device's clock, so it outranked the device that actually
///   produced the position (the sync contract forbids that);
/// - never wrote `currentPosition`, so with no player item loaded the adopt was invisible;
/// - fired mid-load.
///
/// The clock advances on every read, so any stamp a seek takes differs from the init
/// stamp — a seek is observable through `playbackEventTime` alone.
@MainActor
final class ServerWinsCatchUpTests: XCTestCase {

    private var container: ModelContainer!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!

    private let testProfileId = "test-serverwins-catchup"
    private let feedUrl = "https://catchup.example.com/feed"
    private let guid = "catchup-ep"
    /// The other device's event time: far from anything the advancing clock produces, and NEWER than it. The catch-up
    /// adopts only a row whose event time is newer than this device's last local change.
    private let remoteEventTime = Date(timeIntervalSince1970: 1_815_000_000)

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        CatchUpURLProtocol.reset()
    }

    override func tearDown() async throws {
        tearDownWorld()
        clearTestDefaults()
        CatchUpURLProtocol.reset()
        try await super.tearDown()
    }

    // MARK: - Fixture

    private enum Source {
        /// A row already in the action history (gPodder pull, or any profile's own record).
        case recorded(position: Int, total: Int?)
        /// A recorded row whose event time was unreadable — parsed as 0.
        case recordedUndated(position: Int)
        /// A Pro `/playback/recent` row served by a real `YourPodsProClient`.
        case proWindow(position: Int, duration: Int)
    }

    private struct Row {
        let name: String
        let source: Source
        let itemDuration: Int?
        let inTransition: Bool
        /// nil = the catch-up must not move the player at all.
        let adoptedPosition: Int?
    }

    private func buildWorld(pro: Bool) {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        if pro {
            let profile = ServerProfile(
                id: testProfileId, name: "Pro Catch-up", baseUrl: "https://api.yourpods.app",
                username: "test", deviceId: "test-device", profileType: .yourpodsPro,
                proProfileName: "catchup"
            )
            UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
        }

        let clock = AdvancingClock(start: 1_800_000_000)
        audioManager = AudioManager(now: { clock.next() })
        manager = PodcastManager(modelContext: container.mainContext)
        settingsManager = SettingsManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.settingsManager = settingsManager
        // A catch-up records its agreement. Left on its default the store is a real profile-scoped file, and a version
        // one run agreed on would decline the same row in the next.
        let baselineFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("catchup-baselines-\(UUID().uuidString).json")
        baselineFiles.append(baselineFile)
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineFile)
    }

    private var baselineFiles: [URL] = []

    private func tearDownWorld() {
        baselineFiles.forEach { try? FileManager.default.removeItem(at: $0) }
        baselineFiles = []
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: testProfileId)
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        container = nil
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId", "serverProfiles",
                    "lastEpisodeActionSync_\(testProfileId)",
                    "episodeActionMap", "syncConflictCounts", "syncConflictStrategy"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    private func seedRecordedAction(position: Int, total: Int?, timestamp: Int? = nil) {
        let action = EpisodeAction(
            podcast: feedUrl, episode: "https://catchup.example.com/\(guid).mp3", guid: guid,
            action: "play", timestamp: timestamp ?? Int(remoteEventTime.timeIntervalSince1970),
            position: position, started: 0, total: total, device: "other-device"
        )
        UserDefaults.standard.set(try! JSONEncoder().encode([guid: action]), forKey: "episodeActionMap")
        manager.loadActionMap()
    }

    /// Wires a real Pro client and drains the launch pull `setSyncClient` starts — with
    /// nothing loaded and every request answered `{}` — so it cannot act inside the row.
    private func wireProClient() async {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [CatchUpURLProtocol.self]
        let client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: CatchUpStubAuthProvider(),
            session: URLSession(configuration: sessionConfig)
        )
        manager.setSyncClient(client, deviceId: "test-device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
    }

    /// `wireProClient()`, then serves the row's window and files it with one explicit pull.
    private func wireProClientAndFileWindow(position: Int, duration: Int) async throws {
        await wireProClient()

        let updatedAt = ISO8601DateFormatter().string(from: remoteEventTime)
        CatchUpURLProtocol.stickyBodiesByPath["/playback/recent"] = Data("""
        {
          "states": [
            {
              "podcastUrl": "\(feedUrl)",
              "episodeUrl": "https://catchup.example.com/\(guid).mp3",
              "episodeGuid": "\(guid)",
              "positionSec": \(position),
              "durationSec": \(duration),
              "updatedAt": "\(updatedAt)",
              "clientUpdatedAt": "\(updatedAt)",
              "completed": false,
              "version": 3
            }
          ],
          "timestamp": "\(updatedAt)"
        }
        """.utf8)
        _ = try await manager.syncEpisodeActions(force: false, strategy: .serverWins)
    }

    // MARK: - Catch-up

    func test_catchUp_neverSeeksIntoCompletionWindow_andAdoptsWithRemoteEventTime() async throws {
        let rows: [Row] = [
            Row(name: "near the end of a known total",
                source: .recorded(position: 3590, total: 3600), itemDuration: 3600,
                inTransition: false, adoptedPosition: nil),
            Row(name: "EDGE: another app's exact finish, no local duration",
                source: .recorded(position: 3600, total: 3600), itemDuration: nil,
                inTransition: false, adoptedPosition: nil),
            Row(name: "EDGE: near the end of the local duration, no reported total",
                source: .recorded(position: 3590, total: nil), itemDuration: 3600,
                inTransition: false, adoptedPosition: nil),
            Row(name: "EDGE: the end of an episode under a minute",
                source: .recorded(position: 50, total: 50), itemDuration: 50,
                inTransition: false, adoptedPosition: nil),
            Row(name: "mid-episode and ahead",
                source: .recorded(position: 1200, total: 3600), itemDuration: 3600,
                inTransition: false, adoptedPosition: 1200),
            // A stampless row is never adopted: it would keep this device's old stamp over another device's position, and
            // the next push would republish that position as this device's own.
            Row(name: "EDGE: mid-episode and ahead, event time unreadable",
                source: .recordedUndated(position: 1200), itemDuration: 3600,
                inTransition: false, adoptedPosition: nil),
            Row(name: "EDGE: mid-episode and ahead, but mid-load",
                source: .recorded(position: 1200, total: 3600), itemDuration: 3600,
                inTransition: true, adoptedPosition: nil),
            Row(name: "Pro: near the end, not completed",
                source: .proWindow(position: 3590, duration: 3600), itemDuration: 3600,
                inTransition: false, adoptedPosition: nil),
            Row(name: "Pro positive control: mid-episode and ahead",
                source: .proWindow(position: 1200, duration: 3600), itemDuration: 3600,
                inTransition: false, adoptedPosition: 1200),
        ]

        for row in rows {
            tearDownWorld()
            clearTestDefaults()
            CatchUpURLProtocol.reset()

            switch row.source {
            case let .recorded(position, total):
                buildWorld(pro: false)
                seedRecordedAction(position: position, total: total)
            case let .recordedUndated(position):
                buildWorld(pro: false)
                seedRecordedAction(position: position, total: 3600, timestamp: 0)
            case let .proWindow(position, duration):
                buildWorld(pro: true)
                try await wireProClientAndFileWindow(position: position, duration: duration)
            }

            settingsManager.syncConflictStrategy = .serverWins
            XCTAssertEqual(settingsManager.syncConflictStrategy, .serverWins, "precondition [\(row.name)]")
            audioManager.currentItem = QueueItem(
                id: guid, title: "Catch-up Episode", podcastTitle: "Catch-up Show",
                audioUrl: "https://catchup.example.com/\(guid).mp3", artworkUrl: nil,
                durationSeconds: row.itemDuration, positionSeconds: 0,
                podcastUrl: feedUrl, pubDate: nil
            )
            XCTAssertNotNil(manager.getLatestAction(for: guid),
                            "precondition [\(row.name)]: the row must be filed under the key the catch-up reads")
            if row.inTransition { audioManager.testableSetTransitionState(true) }

            let positionBefore = audioManager.currentPosition
            let eventTimeBefore = audioManager.playbackEventTime

            await playerManager.syncPlaybackState()

            if let adopted = row.adoptedPosition {
                XCTAssertEqual(audioManager.currentPosition, TimeInterval(adopted), "[\(row.name)] currentPosition")
                XCTAssertEqual(audioManager.currentItem?.positionSeconds, adopted, "[\(row.name)] item position")
                XCTAssertEqual(audioManager.playbackEventTime, remoteEventTime,
                               "[\(row.name)] an adopt carries the other device's event time, not this device's clock")
            } else {
                XCTAssertEqual(audioManager.currentPosition, positionBefore, "[\(row.name)] must not move the player")
                XCTAssertEqual(audioManager.playbackEventTime, eventTimeBefore,
                               "[\(row.name)] must not seek — a seek stamps this device's clock")
            }
            if row.inTransition { audioManager.testableSetTransitionState(false) }
        }
    }

    // MARK: - The catch-up adopts only a row that is newer AND another writer's

    private let audioUrl = "https://catchup.example.com/catchup-ep.mp3"
    /// The advancing clock starts here; every local stamp is a few seconds past it.
    private let clockStart = 1_800_000_000

    /// A Pro world with the episode loaded and paused at `localPosition`, and optionally this device's agreed baseline
    /// and its own row in the action map. `observed`: the listener seeked there (a fresh local stamp and an observed
    /// place). Otherwise the place is a load's snapshot nobody has heard (`positionAwaitsObservation`), stamped at the press.
    private func buildProWorldLoaded(localPosition: Int, baseline: Int64?, localMapRow: Bool,
                                     observed: Bool = true) async throws -> URL {
        buildWorld(pro: true)
        let baselineFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("catchup-gate-baselines-\(UUID().uuidString).json")
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineFile)
        await wireProClient()
        settingsManager.syncConflictStrategy = .serverWins
        audioManager.currentItem = QueueItem(
            id: guid, title: "Catch-up Episode", podcastTitle: "Catch-up Show",
            audioUrl: audioUrl, artworkUrl: nil, durationSeconds: 3600, positionSeconds: localPosition,
            podcastUrl: feedUrl, pubDate: nil
        )
        if observed {
            audioManager.seek(to: TimeInterval(localPosition))      // the listener's own act: a fresh local stamp
        } else {
            audioManager.testableSetPlaybackState(position: TimeInterval(localPosition), duration: 3600)
            audioManager.setPositionAwaitsObservationForTest(true)
        }
        if let baseline {
            playerManager.playbackBaselines.recordAgreement(episodeUrl: audioUrl, version: baseline, completed: false)
        }
        if localMapRow {
            manager.episodeActionSync.sendActionLocally(EpisodeAction(
                podcast: feedUrl, episode: audioUrl, guid: guid, action: "play",
                timestamp: Int(audioManager.playbackEventTime.timeIntervalSince1970), position: localPosition,
                started: 0, total: 3600, device: nil))
        }
        return baselineFile
    }

    private func serveRecentRow(position: Int, version: Int64?, eventSecond: Int,
                                episodeUrl: String? = nil, podcastUrl: String? = nil) {
        let stamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(eventSecond)))
        let versionField = version.map { ", \"version\": \($0)" } ?? ""
        CatchUpURLProtocol.stickyBodiesByPath["/playback/recent"] = Data("""
        {"states": [{"podcastUrl": "\(podcastUrl ?? feedUrl)", "episodeUrl": "\(episodeUrl ?? audioUrl)", "episodeGuid": "\(guid)",
                     "positionSec": \(position), "durationSec": 3600, "completed": false\(versionField),
                     "updatedAt": "\(stamp)", "clientUpdatedAt": "\(stamp)"}],
         "timestamp": "\(stamp)"}
        """.utf8)
    }

    /// Scenario: the loaded episode has a local place (5:00) and the pull delivers another device's diverging row (25:00).
    /// Server Wins adopts it only when the row's version is above the one this device agreed on AND its event time is
    /// newer than this device's last local change. Then the agreement is recorded, so the next push carries the row's
    /// version. Before: any map row ahead of the player was adopted, whether or not this pull delivered it.
    func test_catchUp_adoptsOnlyANewerRowOfAnotherWriter_andRecordsTheAgreement() async throws {
        let newer = clockStart + 1_000, older = clockStart - 1_000
        let rows: [(name: String, baseline: Int64?, localMapRow: Bool, rowVersion: Int64?, rowSecond: Int,
                    adopts: Bool, baselineAfter: Int64?)] = [
            ("(a) newer, higher version, over a local map position", 2, true, 5, newer, true, 5),
            ("(a) newer, versioned, no baseline yet", nil, true, 5, newer, true, 5),
            ("(b) re-delivered at the agreed version, local listening unpushed", 2, true, 2, newer, false, 2),
            ("below the agreed version", 5, true, 2, newer, false, 5),
            ("(c) older than the local stamp, the listener seeked here, no map row yet", 2, false, 5, older, false, 2),
            ("(c) older, seeked here, no baseline, no map row", nil, false, 5, older, false, nil),
            ("server: version up but event time not newer (an older gPodder write, position by GREATEST)", 2, true, 7, older, false, 2),
            ("EDGE: newer, but the row carries no version", 2, true, nil, newer, false, 2),
        ]
        for row in rows {
            tearDownWorld()
            clearTestDefaults()
            CatchUpURLProtocol.reset()
            let baselineFile = try await buildProWorldLoaded(localPosition: 300, baseline: row.baseline, localMapRow: row.localMapRow)
            defer { try? FileManager.default.removeItem(at: baselineFile) }
            serveRecentRow(position: 1500, version: row.rowVersion, eventSecond: row.rowSecond)
            let localStamp = audioManager.playbackEventTime
            XCTAssertEqual(audioManager.currentPosition, 300, "precondition [\(row.name)]")

            await playerManager.syncPlaybackState()

            if row.adopts {
                XCTAssertEqual(audioManager.currentPosition, 1500, "[\(row.name)] the catch-up happens")
                XCTAssertEqual(audioManager.playbackEventTime, Date(timeIntervalSince1970: TimeInterval(row.rowSecond)),
                               "[\(row.name)] and keeps the other device's event time")
            } else {
                XCTAssertEqual(audioManager.currentPosition, 300, "[\(row.name)] the player stays")
                XCTAssertEqual(audioManager.playbackEventTime, localStamp, "[\(row.name)] nothing adopts or seeks")
            }
            XCTAssertEqual(playerManager.playbackBaselines.baseline(for: audioUrl)?.syncedVersion, row.baselineAfter,
                           "[\(row.name)] the agreed version")
        }
    }

    /// `playback_states` is keyed by account. A pull that was on the wire when the active profile changed is the previous
    /// account's: neither its position nor its version may land in the player or the baselines of the next one.
    func test_catchUp_isDropped_whenTheActiveProfileChangedWhileThePullWasOnTheWire() async throws {
        let baselineFile = try await buildProWorldLoaded(localPosition: 300, baseline: 2, localMapRow: true)
        defer { try? FileManager.default.removeItem(at: baselineFile) }
        serveRecentRow(position: 1500, version: 5, eventSecond: clockStart + 1_000)
        let localStamp = audioManager.playbackEventTime
        var switched = false
        CatchUpURLProtocol.beforeAnsweringRecent = { [self] in
            UserDefaults.standard.set("test-serverwins-catchup-other", forKey: "activeProfileId")
            playerManager.setSyncClient(QueueCASSpy(), deviceId: "other-device")
            playerManager.cancelInFlightPlaybackSync()      // the next profile's own launch pull is not under test
            switched = true
        }

        await playerManager.syncPlaybackState()

        XCTAssertTrue(switched, "precondition: the profile changed while the pull was on the wire")
        XCTAssertEqual(audioManager.currentPosition, 300, "the previous account's position moved the player")
        XCTAssertEqual(audioManager.playbackEventTime, localStamp, "nothing adopts or seeks")
        XCTAssertEqual(playerManager.playbackBaselines.baseline(for: audioUrl)?.syncedVersion, 2,
                       "the previous account's row version became the baseline")
    }

    /// Scenario (d): after a catch-up to v5, a claim goes out only once the listener acts here, and it carries
    /// baseVersion 5: the version of the row it was adopted from, not the one agreed before the catch-up.
    func test_catchUp_theNextPushWaitsForALocalObservation_andCarriesTheAdoptedVersion() async throws {
        let baselineFile = try await buildProWorldLoaded(localPosition: 300, baseline: 2, localMapRow: true)
        defer { try? FileManager.default.removeItem(at: baselineFile) }
        serveRecentRow(position: 1500, version: 5, eventSecond: clockStart + 1_000)
        await playerManager.syncPlaybackState()
        XCTAssertEqual(audioManager.currentPosition, 1500, "precondition: the catch-up happened")
        let item = try XCTUnwrap(audioManager.currentItem)
        let spy = ProOrchestratorSpy()

        let withheld = await playerManager.pushPlaybackWithCAS(
            item: item, positionSec: audioManager.currentPosition, nowPlaying: true, completed: nil, client: spy,
            eventTime: audioManager.playbackEventTimeForSync, attempt: 1)
        let callsBeforeTheListenerActs = await spy.syncPlaybackCalls.count
        XCTAssertEqual(withheld, .notSent, "an adopted place claims nothing until the listener acts on it")
        XCTAssertEqual(callsBeforeTheListenerActs, 0)

        audioManager.seek(to: 1510)                              // a local observation
        _ = await playerManager.pushPlaybackWithCAS(
            item: item, positionSec: audioManager.currentPosition, nowPlaying: true, completed: nil, client: spy,
            eventTime: audioManager.playbackEventTimeForSync, attempt: 1)

        let calls = await spy.syncPlaybackCalls
        let stamps = await spy.syncPlaybackStamps
        XCTAssertEqual(calls.map(\.baseVersion), [5], "the push names the adopted row's version")
        XCTAssertEqual(calls.map(\.positionSec), [1510])
        XCTAssertEqual(stamps, [audioManager.playbackEventTime], "stamped with the listener's own act, not the adopted row's time")
    }

    /// A press is not a position observation. On a fresh load whose place nobody has heard yet
    /// (a snapshot still awaiting observation, or position 0) the load's own stamp is not "this device's last change"
    /// to the position, so another device's row stamped BEFORE the press still catches the player up, as it did before
    /// the event-time gate. Once the engine has produced the place, the gate applies. The stamped-row and
    /// version-above-baseline checks hold throughout.
    func test_catchUp_onAnUnobservedLoad_ignoresTheLoadsStamp_untilThePlaceIsHeard() async throws {
        let older = clockStart - 1_000
        let rows: [(name: String, localPosition: Int, awaits: Bool, baseline: Int64?, rowVersion: Int64?, adopts: Bool)] = [
            ("fresh load at 0, no map entry, row stamped before the press", 0, true, nil, 5, true),
            ("EDGE: position 0, nothing awaiting", 0, false, nil, 5, true),
            ("loaded from a saved place nobody has heard", 300, true, nil, 5, true),
            ("after a real tick: the place was heard", 12, false, nil, 5, false),
            ("unobserved, but the row is at the agreed version", 0, true, 5, 5, false),
            ("unobserved, but the row carries no version", 0, true, nil, nil, false),
        ]
        for row in rows {
            tearDownWorld()
            clearTestDefaults()
            CatchUpURLProtocol.reset()
            let baselineFile = try await buildProWorldLoaded(localPosition: row.localPosition, baseline: row.baseline,
                                                             localMapRow: false, observed: false)
            defer { try? FileManager.default.removeItem(at: baselineFile) }
            audioManager.setPositionAwaitsObservationForTest(row.awaits)
            serveRecentRow(position: 1500, version: row.rowVersion, eventSecond: older)
            XCTAssertLessThan(Date(timeIntervalSince1970: TimeInterval(older)), audioManager.playbackEventTime,
                              "precondition [\(row.name)]: the row is stamped before this device's press")

            await playerManager.syncPlaybackState()

            XCTAssertEqual(audioManager.currentPosition, row.adopts ? 1500 : TimeInterval(row.localPosition), "[\(row.name)]")
            XCTAssertEqual(playerManager.playbackBaselines.baseline(for: audioUrl)?.syncedVersion,
                           row.adopts ? row.rowVersion : row.baseline, "[\(row.name)] the agreed version")
        }
    }

    /// The window row is the one the seated action came from. It counts for the loaded episode when its URL is the
    /// loaded one, or when its GUID and its podcast both are: a server row keyed by another URL for the same episode
    /// (a re-published enclosure) still catches up, and a GUID two shows share never matches the other show's row.
    func test_catchUp_matchesTheWindowRowByGuidWithinTheSamePodcast() async throws {
        let newer = clockStart + 1_000
        let otherUrl = "https://cdn2.catchup.example.com/catchup-ep-v2.mp3"
        let rows: [(name: String, episodeUrl: String, podcastUrl: String?, adopts: Bool)] = [
            ("same GUID and podcast, another enclosure URL", otherUrl, nil, true),
            ("EDGE: same GUID, another show", otherUrl, "https://other-show.example.com/feed", false),
        ]
        for row in rows {
            tearDownWorld()
            clearTestDefaults()
            CatchUpURLProtocol.reset()
            let baselineFile = try await buildProWorldLoaded(localPosition: 300, baseline: nil, localMapRow: false)
            defer { try? FileManager.default.removeItem(at: baselineFile) }
            serveRecentRow(position: 1500, version: 5, eventSecond: newer, episodeUrl: row.episodeUrl, podcastUrl: row.podcastUrl)

            await playerManager.syncPlaybackState()

            XCTAssertEqual(manager.getLatestAction(for: guid)?.position, 1500, "precondition [\(row.name)]: the row is filed under the GUID")
            XCTAssertEqual(audioManager.currentPosition, row.adopts ? 1500 : 300, "[\(row.name)]")
            XCTAssertEqual(playerManager.playbackBaselines.baseline(for: row.episodeUrl)?.syncedVersion, row.adopts ? 5 : nil,
                           "[\(row.name)] the agreement is recorded under the row's own URL, the key its version belongs to")
        }
    }

    /// A window row's position is compared as whole seconds without trapping: a value that is not finite or does not fit
    /// an `Int` names no position, so its row is refused.
    func test_windowRowWholeSeconds_neverTraps() {
        let rows: [(Double, Int?)] = [
            (1500, 1500), (1500.9, 1500), (0, 0), (-3.5, -3),
            (.nan, nil), (.infinity, nil), (-.infinity, nil), (1e300, nil), (-1e300, nil),
        ]
        for (seconds, expected) in rows {
            XCTAssertEqual(PlayerManager.wholeSeconds(ofWindowRowPosition: seconds), expected, "\(seconds)")
        }
    }

    // MARK: - This device's own echo is never caught up to

    /// This device pushed 12:30 (v2) and then went back to 5:00. The next pull returns its own 12:30 row. That row raised a
    /// pull conflict, and the conflict is what kept Server Wins from catching up to it. The own-echo gate drops the conflict for a row at
    /// this device's agreed version, so the catch-up must still treat it as this device's own: an older place of ours is
    /// never adopted over the later local playhead.
    func test_catchUp_neverAdoptsThisDevicesOwnEcho_overALaterLocalPlayhead() async throws {
        buildWorld(pro: true)
        let audioUrl = "https://catchup.example.com/\(guid).mp3"
        let podcast = Podcast(url: feedUrl, title: "Catch-up Show")
        container.mainContext.insert(podcast)
        let episode = Episode(guid: guid, title: "Catch-up Episode", audioUrl: audioUrl, pubDate: Date(),
                              durationSeconds: 3600, podcast: podcast)
        episode.listenedSeconds = 300
        container.mainContext.insert(episode)
        try container.mainContext.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
        let baselineFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("catchup-echo-baselines-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: baselineFile) }
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineFile)
        await wireProClient()

        playerManager.playbackBaselines.recordAgreement(episodeUrl: audioUrl, version: 2, completed: false)
        manager.episodeActionSync.sendActionLocally(EpisodeAction(
            podcast: feedUrl, episode: audioUrl, guid: guid, action: "play",
            timestamp: Int(remoteEventTime.timeIntervalSince1970) - 30, position: 300, started: 0, total: 3600, device: nil
        ))
        let stamp = ISO8601DateFormatter().string(from: remoteEventTime)
        CatchUpURLProtocol.stickyBodiesByPath["/playback/recent"] = Data("""
        {"states": [{"podcastUrl": "\(feedUrl)", "episodeUrl": "\(audioUrl)", "episodeGuid": "\(guid)",
                     "positionSec": 750, "durationSec": 3600, "completed": false, "version": 2,
                     "updatedAt": "\(stamp)", "clientUpdatedAt": "\(stamp)"}],
         "timestamp": "\(stamp)"}
        """.utf8)
        settingsManager.syncConflictStrategy = .serverWins
        audioManager.currentItem = QueueItem(
            id: guid, title: "Catch-up Episode", podcastTitle: "Catch-up Show",
            audioUrl: audioUrl, artworkUrl: nil, durationSeconds: 3600, positionSeconds: 300,
            podcastUrl: feedUrl, pubDate: nil
        )
        let positionBefore = audioManager.currentPosition
        let eventTimeBefore = audioManager.playbackEventTime

        await playerManager.syncPlaybackState()

        XCTAssertEqual(manager.getLatestAction(for: guid)?.position, 750, "precondition: the pull seated this device's own row")
        XCTAssertEqual(audioManager.currentPosition, positionBefore, "this device's own older place is never caught up to")
        XCTAssertEqual(audioManager.playbackEventTime, eventTimeBefore, "and nothing adopts or seeks")
    }
}

// MARK: - Test doubles

/// Returns a strictly later instant on every read.
private final class AdvancingClock: @unchecked Sendable {
    private var seconds: TimeInterval
    init(start: TimeInterval) { seconds = start }
    func next() -> Date {
        seconds += 1
        return Date(timeIntervalSince1970: seconds)
    }
}

private final class CatchUpStubAuthProvider: AuthProvider, @unchecked Sendable {
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { "test@example.com" }
    func signIn(email: String, password: String) async throws -> String { "stub-token" }
    func createUser(email: String, password: String) async throws -> String { "stub-token" }
    func getValidToken() async throws -> String { "stub-token" }
    func signOut() async {}
}

/// Answers every request to a matching path with the same body; everything else gets `{}`.
private final class CatchUpURLProtocol: URLProtocol {
    nonisolated(unsafe) static var stickyBodiesByPath: [String: Data] = [:]
    /// Run once on the main actor, to completion, before the next `/playback/recent` request is answered: what happens
    /// on the device while that pull is on the wire.
    nonisolated(unsafe) static var beforeAnsweringRecent: (@MainActor () -> Void)?

    static func reset() { stickyBodiesByPath = [:]; beforeAnsweringRecent = nil }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        if path.contains("/playback/recent"), let hook = Self.beforeAnsweringRecent {
            Self.beforeAnsweringRecent = nil
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor in
                hook()
                done.signal()
            }
            done.wait()
        }
        let body = Self.stickyBodiesByPath.first { path.contains($0.key) }?.value ?? Data("{}".utf8)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

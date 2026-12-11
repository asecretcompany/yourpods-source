import XCTest
import SwiftData
@testable import YourPods

/// Tests for the per-podcast settings sync merge fix:
/// 1. Field-level merging (local overrides win, server fills gaps)
/// 2. Numeric type coercion (server sends double for int fields)
/// 3. Integration: orchestrator applies server settings even when local overrides exist
@MainActor
final class PerPodcastSettingsMergeTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private let testProfileId = "test-profile-merge"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager

        // Set up a Pro profile for sync
        let proProfile = ServerProfile(
            id: testProfileId,
            name: "Pro Merge Test",
            baseUrl: "https://api.yourpods.app",
            username: "test",
            deviceId: "test-device",
            profileType: .yourpodsPro,
            proProfileName: "testmerge"
        )
        let profiles = try! JSONEncoder().encode([proProfile])
        UserDefaults.standard.set(profiles, forKey: "serverProfiles")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        // A device that has synced this account's per-podcast settings before, so each test's sync is push-then-pull. A first
        // sync for the account pulls first; `PodcastSettingsDeltaCursorTests` covers that.
        UserDefaults.standard.set(SettingsManager.testAccountKey("test"), forKey: "proPodcastSettingsBaseAccount_testmerge")
        settingsManager = SettingsManager.withTestAccounts()
        downloadManager = DownloadManager()
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
    }

    override func tearDown() async throws {
        clearTestDefaults()
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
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
            "pendingSubscriptionAdds_\(testProfileId)",
            "pendingSubscriptionFetches_\(testProfileId)",
            "pendingSubscriptionRemovals_\(testProfileId)",
            "episodeActionMap",
            "savedQueue",
            "savedCurrentItem",
            "savedCurrentPosition",
            "serverProfiles",
            "proFirstSyncCompleted_testmerge",
            "proSettingsBaseAccount_testmerge",
            "proFirstReconcileOwedAfterSwitch_testmerge",
            "proPodcastSettingsAccountChanged_testmerge",
            "proSettingsCarriedFromAnotherAccount_testmerge",
            "proFirstSyncGuardBeforeThisBuild_testmerge",
            "proPodcastSettingsBaseAccount_testmerge",
            "proPodcastSettingsFirstPullOwed_testmerge",
            "proPodcastSettingsFirstPullAfterSwitch_testmerge",
            "proPodcastSettingsCarriedFromAnotherAccount_testmerge",
            "lastPodcastSettingsSyncTimestamp_testmerge",
            "proPodcastSettingsBase_testmerge",
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Field-Level Merge Tests

    /// When local has skipIntro=15 and server has skipOutro=20,
    /// the merged result must contain BOTH values.
    func test_fieldLevelMerge_serverFillsGaps() {
        var local = PodcastSettings()
        local.skipIntroSeconds = 15

        var server = PodcastSettings()
        server.skipOutroSeconds = 20

        let merged = local.merging(serverSettings: server)

        XCTAssertEqual(merged.skipIntroSeconds, 15,
                       "Local skipIntro must be preserved")
        XCTAssertNotNil(merged.skipOutroSeconds,
                        "Server skipOutro must not be nil after merge")
        XCTAssertEqual(merged.skipOutroSeconds, 20,
                       "Server skipOutro must fill the local gap")
    }

    /// When both local and server set the same field,
    /// the local value must win (local is source of truth for active overrides).
    func test_fieldLevelMerge_localWinsOnConflict() {
        var local = PodcastSettings()
        local.skipIntroSeconds = 15
        local.playbackSpeed = 1.5

        var server = PodcastSettings()
        server.skipIntroSeconds = 30  // server has different value
        server.playbackSpeed = 2.0

        let merged = local.merging(serverSettings: server)

        XCTAssertEqual(merged.skipIntroSeconds, 15,
                       "Local skipIntro must win over server value")
        XCTAssertEqual(merged.playbackSpeed, 1.5,
                       "Local playbackSpeed must win over server value")
    }

    /// Unknown server keys preserved in serverExtras must survive the merge.
    func test_fieldLevelMerge_serverExtrasPreserved() {
        var local = PodcastSettings()
        local.skipIntroSeconds = 15

        var server = PodcastSettings()
        server.skipOutroSeconds = 20
        // `trimSilence`/`volumeBoost` used to stand in for "unknown keys" here.
        // They are modelled properties as of 26.9.0, so using them would
        // make this test claim something untrue about them. Genuinely-unknown
        // keys instead.
        server.serverExtras = ["downloadNetwork": .string("wifi"),
                               "someFuturePlatformKey": .double(1.5)]

        let merged = local.merging(serverSettings: server)

        XCTAssertEqual(merged.serverExtras["downloadNetwork"], .string("wifi"),
                       "Server extras must be preserved in merge")
        XCTAssertEqual(merged.serverExtras["someFuturePlatformKey"], .double(1.5),
                       "Server extras must be preserved in merge")
    }

    // MARK: - Numeric Coercion Tests

    /// Server sends skipIntroSec as .double(15.0) — must parse as skipIntroSeconds = 15.
    func test_numericCoercion_doubleToInt() {
        let payload: [String: AnyCodableValue] = [
            "skipIntroSec": .double(15.0),
            "skipOutroSec": .double(20.0),
        ]

        let settings = PodcastSettings.fromServerPayload(payload)

        XCTAssertEqual(settings.skipIntroSeconds, 15,
                       "Double 15.0 must be coerced to Int 15 for skipIntroSec")
        XCTAssertEqual(settings.skipOutroSeconds, 20,
                       "Double 20.0 must be coerced to Int 20 for skipOutroSec")
    }

    /// `Int(_:)` of a Double outside Int's range (or NaN/inf) is an uncatchable trap; one such per-podcast `skipIntroSec` would crash
    /// every Pro sync on every device. The decode must use the non-trapping conversion the global settings already use.
    func test_fromServerPayload_neverConvertsADoubleWithTheTrappingInt() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Models/PodcastSettings.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "static func fromServerPayload("))
        let end = try XCTUnwrap(source.range(of: "// MARK: - Field-Level Merge", range: start.upperBound..<source.endIndex))
        XCTAssertFalse(source[start.upperBound..<end.lowerBound].contains("Int(v)"),
                       "fromServerPayload converts a server Double with Int(_:), which traps out of range")
    }

    func test_fromServerPayload_skipSeconds_table() {
        let rows: [(value: AnyCodableValue, expected: Int?)] = [
            (.int(15), 15), (.double(15.0), 15),
            (.double(15.6), 16),                       // rounds, exactly as the global skipIntroSec does (AnyCodableValue.asInt)
            (.double(1e20), nil), (.double(-1e20), nil), (.double(.nan), nil), (.double(.infinity), nil),
            (.string("15"), nil),
            (.int(-5), 0), (.double(-15.6), 0),        // negative clamps to 0, as the web reads it ("no skip for this show")
            (.double(15.5), 16),                       // .rounded() is to nearest, ties away from zero (not banker's)
            (.int(5000), 5000), (.double(999.4), 999), // only a value with no Int representation is out of range
        ]
        for row in rows {
            let settings = PodcastSettings.fromServerPayload(["skipIntroSec": row.value, "skipOutroSec": row.value])
            XCTAssertEqual(settings.skipIntroSeconds, row.expected, "\(row.value)")
            XCTAssertEqual(settings.skipOutroSeconds, row.expected, "\(row.value)")
        }
    }

    /// Server sends playbackSpeed as .int(2) — must parse as playbackSpeed = 2.0.
    func test_numericCoercion_playbackSpeedFromInt() {
        let payload: [String: AnyCodableValue] = [
            "playbackSpeed": .int(2),
        ]

        let settings = PodcastSettings.fromServerPayload(payload)

        XCTAssertEqual(settings.playbackSpeed, 2.0,
                       "Int 2 must be coerced to Double 2.0 for playbackSpeed")
    }

    // MARK: - Integration: Orchestrator Merge

    /// Full orchestrator sync: podcast has local skipIntro + server has skipOutro.
    /// After sync, BOTH values must be present locally.
    func test_proSync_mergesServerSettingsWithLocalOverrides() async {
        let spy = PerPodcastSyncSpy()
        // Server has skipOutro=20 (set from web)
        await spy.setServerPodcastSettings([
            ProPodcastSetting(
                podcastUrl: "https://feeds.example.com/podcast",
                payload: ["skipIntroSec": .int(15), "skipOutroSec": .int(20)],
                settings: nil,
                updatedAt: "2026-05-11T20:00:00Z"
            )
        ])
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Local podcast has skipIntro=15 (set on phone) — hasOverrides is true
        let podcast = Podcast(url: "https://feeds.example.com/podcast", title: "Test Pod")
        var settings = PodcastSettings()
        settings.skipIntroSeconds = 15
        podcast.settings = settings
        context.insert(podcast)
        try? context.save()
        manager.subscriptions = [podcast]

        let orchestrator = ProSyncOrchestrator(client: spy)
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        // After sync: local skipIntro preserved AND server skipOutro adopted
        XCTAssertEqual(podcast.effectiveSettings.skipIntroSeconds, 15,
                       "Local skipIntro must survive sync")
        XCTAssertEqual(podcast.effectiveSettings.skipOutroSeconds, 20,
                       "Server skipOutro must be merged into local settings")
    }

    /// When local and server disagree on a field, local must win after sync.
    func test_proSync_localOverrideNotClobberedByServerMerge() async {
        let spy = PerPodcastSyncSpy()
        // Server has skipIntro=30 (stale/different value from web)
        await spy.setServerPodcastSettings([
            ProPodcastSetting(
                podcastUrl: "https://feeds.example.com/podcast",
                payload: ["skipIntroSec": .int(30), "autopilot": .string("off")],
                settings: nil,
                updatedAt: "2026-05-11T20:00:00Z"
            )
        ])
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Local has skipIntro=15 and autopilot=priority (user's active settings)
        let podcast = Podcast(url: "https://feeds.example.com/podcast", title: "Test Pod")
        var settings = PodcastSettings()
        settings.skipIntroSeconds = 15
        settings.autoQueueMode = .priority
        podcast.settings = settings
        context.insert(podcast)
        try? context.save()
        manager.subscriptions = [podcast]

        let orchestrator = ProSyncOrchestrator(client: spy)
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        // Local values must win — push already sent them to server
        XCTAssertEqual(podcast.effectiveSettings.skipIntroSeconds, 15,
                       "Local skipIntro=15 must not be clobbered by server's 30")
        XCTAssertEqual(podcast.effectiveSettings.autoQueueMode, .priority,
                       "Local autopilot=priority must not be clobbered by server's 'off'")
    }
}

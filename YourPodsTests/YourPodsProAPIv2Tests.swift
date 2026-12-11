import XCTest
import SwiftData
@testable import YourPods

// MARK: - Pro Models v2 — Codable Round-Trips

/// Tests for all new API v2 models added in the Groups + Settings v2 update.
final class YourPodsProModelsV2Tests: XCTestCase {

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    // MARK: - ProGroup

    func test_proGroup_codableRoundTrip_preservesAllFields() throws {
        let group = ProGroup(
            id: "550e8400-e29b-41d4-a716-446655440000",
            name: "News",
            sortOrder: 0,
            iconName: "newspaper.fill",
            colorHex: "#FF5733"
        )

        let data = try encoder.encode(group)
        let decoded = try decoder.decode(ProGroup.self, from: data)

        XCTAssertEqual(decoded.id, group.id)
        XCTAssertEqual(decoded.name, group.name)
        XCTAssertEqual(decoded.sortOrder, group.sortOrder)
        XCTAssertEqual(decoded.iconName, group.iconName)
        XCTAssertEqual(decoded.colorHex, group.colorHex)
    }

    func test_proGroup_decodesNullIconName_asNil() throws {
        let json = """
        {"id":"abc","name":"Comedy","sortOrder":1,"iconName":null,"colorHex":null}
        """.data(using: .utf8)!

        let decoded = try decoder.decode(ProGroup.self, from: json)
        XCTAssertNil(decoded.iconName)
        XCTAssertNil(decoded.colorHex)
    }

    // MARK: - ProGroupAssignment

    func test_proGroupAssignment_codableRoundTrip() throws {
        let assignment = ProGroupAssignment(
            podcastUrl: "https://feeds.example.com/news.xml",
            groupId: "550e8400-e29b-41d4-a716-446655440000"
        )

        let data = try encoder.encode(assignment)
        let decoded = try decoder.decode(ProGroupAssignment.self, from: data)

        XCTAssertEqual(decoded.podcastUrl, assignment.podcastUrl)
        XCTAssertEqual(decoded.groupId, assignment.groupId)
    }

    func test_proGroupAssignment_codableRoundTrip_nilGroupId() throws {
        let assignment = ProGroupAssignment(
            podcastUrl: "https://feeds.example.com/tech.xml",
            groupId: nil
        )

        let data = try encoder.encode(assignment)
        let decoded = try decoder.decode(ProGroupAssignment.self, from: data)

        XCTAssertNil(decoded.groupId, "nil groupId (ungrouped) must survive round-trip")
    }

    // MARK: - ProGroupsResponse

    func test_proGroupsResponse_decodesFromAPIShape() throws {
        let json = """
        {
            "profileName": "yourpodspro",
            "groups": [
                {"id":"aaa","name":"News","sortOrder":0,"iconName":"newspaper.fill","colorHex":null},
                {"id":"bbb","name":"Comedy","sortOrder":1,"iconName":"theatermasks.fill","colorHex":null}
            ],
            "timestamp": "2026-04-15T22:00:00Z"
        }
        """.data(using: .utf8)!

        let response = try decoder.decode(ProGroupsResponse.self, from: json)

        XCTAssertEqual(response.profileName, "yourpodspro")
        XCTAssertEqual(response.groups.count, 2)
        XCTAssertEqual(response.groups[0].name, "News")
        XCTAssertEqual(response.groups[1].name, "Comedy")
        XCTAssertEqual(response.timestamp, "2026-04-15T22:00:00Z")
    }

    // MARK: - ProGroupAssignmentsResponse

    func test_proGroupAssignmentsResponse_decodesFromAPIShape() throws {
        let json = """
        {
            "profileName": "yourpodspro",
            "assignments": [
                {"podcastUrl":"https://feeds.example.com/news.xml","groupId":"aaa"},
                {"podcastUrl":"https://feeds.example.com/tech.xml","groupId":"bbb"}
            ],
            "timestamp": "2026-04-15T22:00:00Z"
        }
        """.data(using: .utf8)!

        let response = try decoder.decode(ProGroupAssignmentsResponse.self, from: json)

        XCTAssertEqual(response.profileName, "yourpodspro")
        XCTAssertEqual(response.assignments.count, 2)
        XCTAssertEqual(response.assignments[0].podcastUrl, "https://feeds.example.com/news.xml")
        XCTAssertEqual(response.assignments[0].groupId, "aaa")
    }

    // MARK: - ProProfileSettings

    func test_proProfileSettings_decodesFromAPIShape() throws {
        let json = """
        {
            "profileName": "yourpodspro",
            "payload": {
                "playbackSpeed": 1.5,
                "trimSilence": true,
                "skipForwardSec": 30
            },
            "updatedAt": "2026-04-15T22:00:00Z"
        }
        """.data(using: .utf8)!

        let settings = try decoder.decode(ProProfileSettings.self, from: json)

        XCTAssertEqual(settings.profileName, "yourpodspro")
        XCTAssertNotNil(settings.payload)
        XCTAssertEqual(settings.payload?["playbackSpeed"], .double(1.5))
        XCTAssertEqual(settings.payload?["trimSilence"], .bool(true))
        XCTAssertEqual(settings.payload?["skipForwardSec"], .int(30))
    }

    func test_proProfileSettings_decodesNullPayload() throws {
        let json = """
        {"profileName":"yourpodspro","payload":null,"updatedAt":null}
        """.data(using: .utf8)!

        let settings = try decoder.decode(ProProfileSettings.self, from: json)
        XCTAssertNil(settings.payload)
    }

    // MARK: - ProPodcastSetting resolvedPayload

    func test_proPodcastSetting_resolvedPayload_prefersPayloadOverSettings() throws {
        let json = """
        {
            "podcastUrl": "https://example.com/feed",
            "payload": {"skipIntroSec": 45},
            "settings": {"skipIntroSec": 10},
            "updatedAt": null
        }
        """.data(using: .utf8)!

        let setting = try decoder.decode(ProPodcastSetting.self, from: json)
        XCTAssertEqual(setting.resolvedPayload["skipIntroSec"], .int(45),
                       "payload field takes priority over legacy settings field")
    }

    func test_proPodcastSetting_resolvedPayload_fallsBackToSettings() throws {
        let json = """
        {
            "podcastUrl": "https://example.com/feed",
            "settings": {"skipIntroSec": 30},
            "updatedAt": null
        }
        """.data(using: .utf8)!

        let setting = try decoder.decode(ProPodcastSetting.self, from: json)
        XCTAssertEqual(setting.resolvedPayload["skipIntroSec"], .int(30),
                       "should fall back to legacy settings key when payload is absent")
    }

    // MARK: - ProSubscriptionRemoveRequest

    func test_proSubscriptionRemoveRequest_encodesCorrectly() throws {
        let request = ProSubscriptionRemoveRequest(podcastUrl: "https://feeds.example.com/podcast.xml")
        let data = try encoder.encode(request)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        XCTAssertEqual(json?["podcastUrl"] as? String, "https://feeds.example.com/podcast.xml")
        XCTAssertNil(json?["url"], "should not encode extra url field")
        XCTAssertNil(json?["feedUrl"], "should not encode feedUrl field")
    }

    // MARK: - ProStatsResponse

    func test_proStatsResponse_decodesFromAPIShape() throws {
        let json = """
        {
            "tier": "pro",
            "streak": 12,
            "stats": {
                "totalListenTimeSec": 86400.0,
                "totalContentTimeSec": 172800.0,
                "totalSkippedSec": 3600.0,
                "manualSkipsSec": 2400.0,
                "autoSkipsSec": 1200.0,
                "chapterSkipsSec": 0.0,
                "manualSkipCount": 150,
                "autoSkipCount": 80,
                "chapterSkipCount": 0,
                "uniqueEpisodes": 42,
                "uniquePodcasts": 8
            },
            "topPodcasts": [
                {"podcastUrl": "https://example.com", "listenTimeSec": 36000.0, "episodeCount": 12}
            ],
            "since": "0001-01-01T00:00:00Z"
        }
        """.data(using: .utf8)!

        let response = try decoder.decode(ProStatsResponse.self, from: json)

        XCTAssertEqual(response.tier, "pro")
        XCTAssertEqual(response.streak, 12)
        XCTAssertEqual(response.stats.totalListenTimeSec, 86400.0)
        XCTAssertEqual(response.stats.manualSkipCount, 150)
        XCTAssertEqual(response.topPodcasts?.count, 1)
        XCTAssertEqual(response.topPodcasts?[0].episodeCount, 12)
    }

    func test_proStatsResponse_decodesSyncTierResponse() throws {
        let json = """
        {
            "tier": "sync",
            "since": "0001-01-01T00:00:00Z",
            "streak": 5,
            "stats": {
                "totalListenTimeSec": 86400.0,
                "uniqueEpisodes": 42,
                "uniquePodcasts": 8
            }
        }
        """.data(using: .utf8)!

        let response = try decoder.decode(ProStatsResponse.self, from: json)

        XCTAssertEqual(response.tier, "sync")
        XCTAssertEqual(response.streak, 5)
        XCTAssertEqual(response.stats.totalListenTimeSec, 86400.0)
        XCTAssertEqual(response.stats.uniqueEpisodes, 42)
        XCTAssertEqual(response.stats.uniquePodcasts, 8)
        // Pro-only fields must be nil for sync tier
        XCTAssertNil(response.stats.totalContentTimeSec,
                     "Sync tier must not include totalContentTimeSec")
        XCTAssertNil(response.stats.totalSkippedSec,
                     "Sync tier must not include totalSkippedSec")
        XCTAssertNil(response.stats.manualSkipCount,
                     "Sync tier must not include manualSkipCount")
        XCTAssertNil(response.topPodcasts,
                     "Sync tier must not include topPodcasts")
        XCTAssertNil(response.dailyTrend,
                     "Sync tier must not include dailyTrend")
    }

    func test_proStatsResponse_decodesProTierWithDailyTrend() throws {
        let json = """
        {
            "tier": "pro",
            "since": "2026-04-01T00:00:00Z",
            "streak": 30,
            "stats": {
                "totalListenTimeSec": 86400.0,
                "totalContentTimeSec": 90000.0,
                "totalSkippedSec": 3600.0,
                "manualSkipsSec": 1200.0,
                "autoSkipsSec": 1800.0,
                "chapterSkipsSec": 600.0,
                "manualSkipCount": 45,
                "autoSkipCount": 120,
                "chapterSkipCount": 15,
                "uniqueEpisodes": 42,
                "uniquePodcasts": 8
            },
            "topPodcasts": [
                {"podcastUrl": "https://feed.example.com/rss", "listenTimeSec": 14400.0, "episodeCount": 12}
            ],
            "dailyTrend": [
                {"date": "2026-05-04", "listenTimeSec": 3600.0, "episodeCount": 3},
                {"date": "2026-05-05", "listenTimeSec": 5400.0, "episodeCount": 5}
            ]
        }
        """.data(using: .utf8)!

        let response = try decoder.decode(ProStatsResponse.self, from: json)

        XCTAssertEqual(response.tier, "pro")
        XCTAssertEqual(response.streak, 30)
        XCTAssertEqual(response.dailyTrend?.count, 2)
        XCTAssertEqual(response.dailyTrend?[0].date, "2026-05-04")
        XCTAssertEqual(response.dailyTrend?[0].listenTimeSec, 3600.0)
        XCTAssertEqual(response.dailyTrend?[0].episodeCount, 3)
        XCTAssertEqual(response.dailyTrend?[1].listenTimeSec, 5400.0)
        XCTAssertEqual(response.topPodcasts?.count, 1)
        XCTAssertEqual(response.topPodcasts?[0].episodeCount, 12)
        // Pro-only fields present
        XCTAssertEqual(response.stats.totalContentTimeSec, 90000.0)
        XCTAssertEqual(response.stats.totalSkippedSec, 3600.0)
        XCTAssertEqual(response.stats.manualSkipCount, 45)
    }

    func test_dailyTrendEntry_decodesFromAPIShape() throws {
        let json = """
        {"date": "2026-05-05", "listenTimeSec": 7200.5, "episodeCount": 6}
        """.data(using: .utf8)!

        let entry = try decoder.decode(DailyTrendEntry.self, from: json)

        XCTAssertEqual(entry.date, "2026-05-05")
        XCTAssertEqual(entry.listenTimeSec, 7200.5)
        XCTAssertEqual(entry.episodeCount, 6)
        XCTAssertEqual(entry.id, "2026-05-05", "id should derive from date")
    }

    func test_statsPeriod_mapsToCorrectSinceDate() {
        // All time → nil
        XCTAssertNil(StatsPeriod.allTime.sinceDate,
                     "All Time should return nil since date")

        // Week → ~7 days ago. Seven calendar days back at the same wall-clock time, so in the week after a daylight
        // saving change the interval is an hour longer or shorter (it went red on 2026-11-01, the US change).
        let weekDate = StatsPeriod.week.sinceDate!
        let weekInterval = Date.now.timeIntervalSince(weekDate)
        XCTAssertEqual(weekInterval, 7 * 86400, accuracy: 3600 + 120,
                       "Week period should be ~7 days ago, give or take a daylight saving hour")

        // Month → ~30 days ago
        let monthDate = StatsPeriod.month.sinceDate!
        let monthInterval = Date.now.timeIntervalSince(monthDate)
        XCTAssertGreaterThan(monthInterval, 27 * 86400,
                             "Month period should be at least 27 days ago")
        XCTAssertLessThan(monthInterval, 32 * 86400,
                          "Month period should be at most 31 days ago")

        // Year → ~365 days ago
        let yearDate = StatsPeriod.year.sinceDate!
        let yearInterval = Date.now.timeIntervalSince(yearDate)
        XCTAssertGreaterThan(yearInterval, 364 * 86400,
                             "Year period should be at least 364 days ago")
    }

    // MARK: - ProStatsEvent

    func test_proStatsEvent_listenEvent_encodesEventType() throws {
        let event = ProStatsEvent(
            podcastUrl: "https://feeds.example.com/podcast.xml",
            episodeUrl: "https://cdn.example.com/ep1.mp3",
            episodeGuid: "abc-123",
            eventType: .listen,
            fromPosSec: 0,
            toPosSec: 120.5,
            durationSec: 60.25,
            contentSec: 120.5,
            speed: 2.0,
            deviceId: "yourpods-ios"
        )

        let data = try encoder.encode(event)
        let decoded = try decoder.decode(ProStatsEvent.self, from: data)

        XCTAssertEqual(decoded.eventType, .listen)
        XCTAssertEqual(decoded.speed, 2.0)
        XCTAssertEqual(decoded.toPosSec, 120.5)
    }

    func test_proStatsEvent_skipManual_encodesCorrectRawValue() throws {
        let event = ProStatsEvent(
            podcastUrl: nil,
            episodeUrl: "https://cdn.example.com/ep1.mp3",
            episodeGuid: nil,
            eventType: .skipManual,
            fromPosSec: 120.5,
            toPosSec: 150.5,
            durationSec: 0,
            contentSec: 30.0,
            speed: 1.0,
            deviceId: "yourpods-ios"
        )

        let data = try encoder.encode(event)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        XCTAssertEqual(json?["eventType"] as? String, "skip_manual",
                       "ProStatsEventType.skipManual must serialize as 'skip_manual'")
    }
}

// MARK: - StatsEventBuffer

/// Tests for the stats event buffer actor.
final class StatsEventBufferTests: XCTestCase {

    private func makeEvent(type: ProStatsEventType = .listen) -> ProStatsEvent {
        ProStatsEvent(
            podcastUrl: "https://feeds.example.com/podcast.xml",
            episodeUrl: "https://cdn.example.com/ep1.mp3",
            episodeGuid: "abc-123",
            eventType: type,
            fromPosSec: 0,
            toPosSec: 60,
            durationSec: 30,
            contentSec: 60,
            speed: 2.0,
            deviceId: "yourpods-ios"
        )
    }

    func test_recordEvent_accumulatesInBuffer() async {
        let buffer = StatsEventBuffer()

        await buffer.record(makeEvent())
        await buffer.record(makeEvent())

        let pending = await buffer.pending
        XCTAssertEqual(pending.count, 2, "Should have 2 buffered events after 2 records")
    }

    func test_flush_returnsAllPendingEvents() async {
        let buffer = StatsEventBuffer()

        await buffer.record(makeEvent(type: .listen))
        await buffer.record(makeEvent(type: .skipManual))

        let flushed = await buffer.flush()

        XCTAssertEqual(flushed.count, 2)
        XCTAssertEqual(flushed[0].eventType, .listen)
        XCTAssertEqual(flushed[1].eventType, .skipManual)
    }

    func test_flush_clearsPendingBuffer() async {
        let buffer = StatsEventBuffer()

        await buffer.record(makeEvent())
        _ = await buffer.flush()

        let remaining = await buffer.pending
        XCTAssertTrue(remaining.isEmpty, "Buffer should be empty after successful flush")
    }

    func test_flush_emptyBuffer_returnsEmptyArray() async {
        let buffer = StatsEventBuffer()
        let flushed = await buffer.flush()
        XCTAssertTrue(flushed.isEmpty, "Flushing an empty buffer should return empty array")
    }

    func test_retainOnFailure_restoresEventsAfterFlushFailed() async {
        let buffer = StatsEventBuffer()

        let event1 = makeEvent(type: .listen)
        let event2 = makeEvent(type: .skipAuto)
        await buffer.record(event1)
        await buffer.record(event2)

        // Simulate flush that will "fail" — grab events, then restore
        let flushed = await buffer.flush()
        // Simulated failure: re-enqueue returned events
        await buffer.restore(flushed)

        let pending = await buffer.pending
        XCTAssertEqual(pending.count, 2, "Events should be restored after a failed flush")
    }
}

// MARK: - Groups Sync First-Pull Guard

/// Tests for the groups first-pull guard logic in PodcastManager.
@MainActor
final class GroupsFirstPullTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let testProfileId = "test-profile-groups"

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "podcastGroups_\(testProfileId)")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "podcastGroups_\(testProfileId)")
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    /// When local groups are empty, server groups should be applied on first pull.
    func test_applyServerGroups_whenLocalIsEmpty_appliesServerGroups() {
        let serverGroups = [
            ProGroup(id: "aaa", name: "News", sortOrder: 0, iconName: "newspaper.fill", colorHex: nil),
            ProGroup(id: "bbb", name: "Comedy", sortOrder: 1, iconName: "theatermasks.fill", colorHex: nil)
        ]

        manager.applyServerGroups(serverGroups, profileId: testProfileId)

        let local = PodcastGroup.loadGroups(forProfileId: testProfileId)
        XCTAssertEqual(local.count, 2, "Server groups should apply when local is empty")
        XCTAssertEqual(local[0].name, "News")
        XCTAssertEqual(local[1].name, "Comedy")
    }

    /// The OLD `guard local.isEmpty else { return }` made this permanently
    /// impossible — a device with any local group could never adopt a
    /// differently-id'd group created elsewhere. The merge-by-id replacement
    /// must ADOPT it instead, while leaving the local-only group alone.
    func test_applyServerGroups_whenLocalHasADifferentGroup_adoptsTheServerGroupToo() {
        // Pre-populate local groups
        let existingGroups = [PodcastGroup(name: "My Local Group", sortOrder: 0)]
        PodcastGroup.saveGroups(existingGroups, forProfileId: testProfileId)

        let serverGroups = [
            ProGroup(id: "aaa", name: "News (from server)", sortOrder: 1, iconName: nil, colorHex: nil)
        ]

        manager.applyServerGroups(serverGroups, profileId: testProfileId)

        let local = PodcastGroup.loadGroups(forProfileId: testProfileId)
        XCTAssertEqual(local.count, 2,
                       "A server group with an id this device has never seen must be adopted, not blocked")
        XCTAssertTrue(local.contains { $0.name == "My Local Group" },
                     "The device's own group must survive the merge")
        XCTAssertTrue(local.contains { $0.name == "News (from server)" },
                     "The server's group must be adopted even though this device already has a group of its own")
    }

    /// For a group id BOTH sides know about, the server's fields win —
    /// this is what stops iOS's push (which always wrote "folder.fill" on create)
    /// from permanently clobbering a web-chosen icon: the next pull adopts it back.
    /// Distinguishable field values on every property, not just the icon, so a
    /// partial-field merge bug can't hide behind one field happening to already match.
    func test_applyServerGroups_sameId_serverFieldsWinForIconNameAndColorAndSortOrder() {
        let existing = [PodcastGroup(id: "shared-id", name: "Tech (local name)", sortOrder: 0,
                                     iconName: "folder.fill", colorHex: "#000000")]
        PodcastGroup.saveGroups(existing, forProfileId: testProfileId)

        let serverGroups = [
            ProGroup(id: "shared-id", name: "Tech (web name)", sortOrder: 5,
                    iconName: "desktopcomputer", colorHex: "#00FF00")
        ]

        manager.applyServerGroups(serverGroups, profileId: testProfileId)

        let local = PodcastGroup.loadGroups(forProfileId: testProfileId)
        XCTAssertEqual(local.count, 1)
        XCTAssertEqual(local[0].name, "Tech (web name)")
        XCTAssertEqual(local[0].sortOrder, 5)
        XCTAssertEqual(local[0].iconName, "desktopcomputer",
                       "Server-chosen icon must win on merge — this is the icon-clobber half")
        XCTAssertEqual(local[0].colorHex, "#00FF00")
    }

    /// A local group NOT present in the server response must be left alone —
    /// merge is additive/preserving, never destructive on the client side, even
    /// though the server's own push is a full replace.
    func test_applyServerGroups_localOnlyGroup_survivesWhenAbsentFromServerResponse() {
        let localOnly = [PodcastGroup(id: "local-only", name: "Not Yet Pushed", sortOrder: 0)]
        PodcastGroup.saveGroups(localOnly, forProfileId: testProfileId)

        // Server response names a DIFFERENT group entirely — "local-only" is absent.
        let serverGroups = [
            ProGroup(id: "other-id", name: "Other Device's Group", sortOrder: 1, iconName: nil, colorHex: nil)
        ]

        manager.applyServerGroups(serverGroups, profileId: testProfileId)

        let local = PodcastGroup.loadGroups(forProfileId: testProfileId)
        XCTAssertTrue(local.contains { $0.id == "local-only" },
                     "A local group absent from the server response must not be deleted by the merge")
    }

    /// Groups push should include all local groups as ProGroup array.
    func test_buildGroupsForSync_returnsAllLocalGroups() {
        let localGroups = [
            PodcastGroup(id: "ccc", name: "Tech", sortOrder: 0, iconName: "desktopcomputer"),
            PodcastGroup(id: "ddd", name: "Science", sortOrder: 1, iconName: "brain.head.profile")
        ]
        PodcastGroup.saveGroups(localGroups, forProfileId: testProfileId)

        let proGroups = manager.buildGroupsForSync(profileId: testProfileId)

        XCTAssertEqual(proGroups.count, 2)
        XCTAssertEqual(proGroups[0].id, "ccc")
        XCTAssertEqual(proGroups[1].id, "ddd")
    }
}

// MARK: - Groups Sync Order (Push-Before-Pull)

/// Regression tests for the "delete bounces back" bug.
///
/// **Root cause:** On first-time Pro sync, local groups are empty.
/// `applyServerGroups` fills local with the server's (possibly stale) state.
/// Then `buildGroupsForSync` pushes that stale state back — a deletion
/// made on another device is permanently lost.
///
/// **Correct order:** Always PUSH local first, then accept server response.
///
/// The fix lives in `PodcastManager.syncGroupsPushThenPull(profileName:client:)`,
/// a new method that:
///   1. Pushes local groups to server
///   2. Applies server response (server is now consistent with local)
@MainActor
final class GroupsSyncOrderTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let testProfileId = "test-profile-order"

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "podcastGroups_\(testProfileId)")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "podcastGroups_\(testProfileId)")
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        // The groups sync hardening added durable, profile-scoped sync bookkeeping
        // (base snapshot / pull-completed / CAS version). Every test in this
        // class addresses the server as "yourpodssync" — clean it up so one
        // test's confirmed-push state can never leak into the next, whether
        // within this run or (UserDefaults persists on-disk in the simulator)
        // a later one.
        UserDefaults.standard.removeObject(forKey: "groupsBase_yourpodssync")
        UserDefaults.standard.removeObject(forKey: "groupsPullCompleted_yourpodssync")
        UserDefaults.standard.removeObject(forKey: "groupsVersion_yourpodssync")
        UserDefaults.standard.removeObject(forKey: "groupsStateOwner_yourpodssync")
        UserDefaults.standard.removeObject(forKey: "groupsSeenFromServer_\(testProfileId)_yourpodssync")
        UserDefaults.standard.removeObject(forKey: "groupsDeliberatelyEmptied_\(testProfileId)")
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - First-time sync regression

    /// Scenario: Brand-new device has no local groups.
    /// Server has [News, Comedy] from another device.
    /// Expected (correct): Local adopts server groups (first-pull is fine here — no deletion to preserve).
    ///
    /// This is the VALID first-pull case — not a bug.
    func test_firstTimePull_adoptsServerGroups() {
        // Local is empty (first time)
        XCTAssertTrue(PodcastGroup.loadGroups(forProfileId: testProfileId).isEmpty)

        let serverGroups = [
            ProGroup(id: "aaa", name: "News", sortOrder: 0, iconName: nil, colorHex: nil),
            ProGroup(id: "bbb", name: "Comedy", sortOrder: 1, iconName: nil, colorHex: nil)
        ]

        // On first time: local is empty → build push payload is empty → push sends []
        let pushPayload = manager.buildGroupsForSync(profileId: testProfileId)
        XCTAssertTrue(pushPayload.isEmpty,
                      "First-time push payload must be empty (nothing local to send)")

        // After push (of nothing), server still returns its existing groups
        // Pull fills local for the first time
        manager.applyServerGroups(serverGroups, profileId: testProfileId)

        let local = PodcastGroup.loadGroups(forProfileId: testProfileId)
        XCTAssertEqual(local.count, 2, "First pull should adopt server groups when local is empty")
    }

    /// Scenario: User had [News, Comedy]. Deleted "News" locally → local: [Comedy].
    /// On next sync, server still has [News, Comedy].
    ///
    /// WRONG order: applyServerGroups first → local becomes [News, Comedy] → push sends stale state.
    /// CORRECT order: buildGroupsForSync → push [Comedy] → server returns [Comedy] → apply [Comedy].
    ///
    /// This test drives the implementation of `syncGroupsPushThenPull`.
    /// RED: Will fail because `syncGroupsPushThenPull` doesn't exist yet.
    func test_syncGroupsPushThenPull_deletionSurvivesSync() async {
        // GIVEN: local has [Comedy] only — "News" was deleted
        let localGroups = [PodcastGroup(id: "bbb", name: "Comedy", sortOrder: 0)]
        PodcastGroup.saveGroups(localGroups, forProfileId: testProfileId)
        // A device that has read the server's list before (a device that never has reads it first).
        UserDefaults.standard.set(true, forKey: "groupsPullCompleted_yourpodssync")

        // Spy client that records call order and returns the pushed groups on GET
        let spy = SpyGroupsProClient()
        // Server will return whatever the app pushes (correct server behavior after push)
        spy.groupsToReturn = [
            ProGroup(id: "bbb", name: "Comedy", sortOrder: 0, iconName: nil, colorHex: nil)
        ]

        // WHEN: sync using the correct push-then-pull method
        // The wire name and the local key are DIFFERENT identifiers in production, so this
        // test passes different values for them — passing one value for both roles aliased
        // them and made the empty-push wipe (see the two tests below) invisible here.
        await manager.syncGroupsPushThenPull(
            profileName: "yourpodssync", localProfileId: testProfileId, client: spy
        )

        // THEN: call order must be push(syncGroups) before pull(getGroups)
        XCTAssertEqual(spy.callOrder, ["syncGroups", "getGroups", "getGroupAssignments"],
                       "Must push before pull — push-first is the invariant (the assignments pull follows the groups pull)")

        // THEN: the push payload that was sent to the server must only contain Comedy
        XCTAssertEqual(spy.pushedGroups?.count, 1, "Should have pushed 1 group (Comedy)")
        XCTAssertEqual(spy.pushedGroups?.first?.name, "Comedy",
                       "Push must NOT include the deleted 'News' group")

        // THEN: local state after sync must still be [Comedy]
        let finalLocal = PodcastGroup.loadGroups(forProfileId: testProfileId)
        XCTAssertEqual(finalLocal.count, 1, "Local must remain [Comedy] after sync")
        XCTAssertFalse(finalLocal.contains(where: { $0.name == "News" }),
                       "Deleted 'News' must not bounce back")
    }

    /// REGRESSION: the wire profile name and the local storage key are different
    /// identifiers, and production always passes different values for them.
    ///
    /// Every group writer persists under `settingsManager.activeProfileId` (a
    /// `UUID().uuidString`), while `ProSyncOrchestrator` passes
    /// `activeProfile.proProfileName` (default `"yourpodssync"`) into sync. When sync
    /// used that one string for both roles it loaded `podcastGroups_yourpodssync` — a
    /// key nothing ever writes — so it pushed `[]` into `POST /groups/sync`, which is
    /// a DELETE-then-INSERT full replace. Result: every Pro sync from an iPhone
    /// deleted every group on the account, including groups created on web (the
    /// server collapses `yourpodssync`/`yourpodspro` to one partition by design).
    ///
    /// The pre-existing order test could not catch this: it passes one value for both
    /// roles, so the two identifiers are aliased and the mismatch cannot appear.
    func test_syncGroupsPushThenPull_usesLocalProfileId_notWireProfileName() async {
        // GIVEN: groups saved under the LOCAL profile id, as every UI writer does
        let localId = "8B1F0C2E-4A77-4E1B-9F3D-000000000001"   // shaped like activeProfileId
        let wireName = "yourpodssync"                           // shaped like proProfileName
        UserDefaults.standard.set(localId, forKey: "activeProfileId")
        defer { UserDefaults.standard.removeObject(forKey: "podcastGroups_\(localId)") }

        PodcastGroup.saveGroups(
            [PodcastGroup(id: "g1", name: "News", sortOrder: 0, iconName: nil, colorHex: nil)],
            forProfileId: localId
        )

        let spy = SpyGroupsProClient()

        // WHEN: sync runs with the two identifiers holding DIFFERENT values
        await manager.syncGroupsPushThenPull(
            profileName: wireName, localProfileId: localId, client: spy
        )

        // THEN: the user's group is pushed. An empty push here is the data-loss bug:
        // the server would DELETE every row in the partition and insert nothing.
        XCTAssertEqual(spy.pushedGroups?.count, 1,
                       "Must push the group stored under activeProfileId — an empty push wipes the account")
        XCTAssertEqual(spy.pushedGroups?.first?.name, "News")
    }

    /// The wire param must still carry the PROFILE NAME, not the local id — the server
    /// partitions on it, so sending the UUID would strand the rows in a private
    /// partition web never reads.
    func test_syncGroupsPushThenPull_sendsWireProfileName_notLocalId() async {
        let localId = "8B1F0C2E-4A77-4E1B-9F3D-000000000002"
        let wireName = "yourpodssync"
        UserDefaults.standard.set(localId, forKey: "activeProfileId")
        defer { UserDefaults.standard.removeObject(forKey: "podcastGroups_\(localId)") }

        PodcastGroup.saveGroups(
            [PodcastGroup(id: "g2", name: "Tech", sortOrder: 0, iconName: nil, colorHex: nil)],
            forProfileId: localId
        )

        let spy = SpyGroupsProClient()
        await manager.syncGroupsPushThenPull(
            profileName: wireName, localProfileId: localId, client: spy
        )

        XCTAssertEqual(spy.pushedProfileNames, [wireName, wireName, wireName],
                       "The first read, the push and the pull must all address the server by profile name")
    }
}

// MARK: - Groups Sync Hardening

/// Coverage for the groups sync hardening: the empty-push guard, the
/// base-snapshot dirty check, decode-failure handling, and the new
/// `{groups, baseVersion, allowEmpty}` wire contract's 409 branches.
///
/// Every test here uses DISTINGUISHABLE values for the wire profile name and
/// the local storage key — the aliasing that let an earlier groups wipe ship with a
/// green suite. `profileName` values below are UUID-suffixed specifically so
/// no test can accidentally observe another test's (or another run's —
/// `UserDefaults.standard` persists on-disk in the simulator) confirmed-push
/// bookkeeping for a shared literal like `"yourpodssync"`.
@MainActor
final class GroupsSyncHardeningTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!

    /// A fresh, never-before-used (profileName, localProfileId) pair so this
    /// test's "has this device ever pulled" state cannot be contaminated by any
    /// other test or prior run.
    private func freshIdentity(_ label: String) -> (profileName: String, localProfileId: String) {
        let suffix = UUID().uuidString
        return ("wire-\(label)-\(suffix)", "local-\(label)-\(suffix)")
    }

    override func setUp() async throws {
        try await super.setUp()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func cleanup(profileName: String, localProfileId: String) {
        UserDefaults.standard.removeObject(forKey: "podcastGroups_\(localProfileId)")
        UserDefaults.standard.removeObject(forKey: "groupsBase_\(profileName)")
        UserDefaults.standard.removeObject(forKey: "groupsPullCompleted_\(profileName)")
        UserDefaults.standard.removeObject(forKey: "groupsVersion_\(profileName)")
        UserDefaults.standard.removeObject(forKey: "groupsStateOwner_\(profileName)")
        UserDefaults.standard.removeObject(forKey: "groupsSeenFromServer_\(localProfileId)_\(profileName)")
        UserDefaults.standard.removeObject(forKey: "groupsDeliberatelyEmptied_\(localProfileId)")
        UserDefaults.standard.removeObject(forKey: "groupAssignmentsBase_\(localProfileId)_\(profileName)")
        UserDefaults.standard.removeObject(forKey: "groupAssignmentsDeliberatelyEmptied_\(localProfileId)")
    }

    // MARK: - (a) Never push empty before a completed pull

    /// THE core groups-hardening regression test: a device that has never pulled for this
    /// profile must not push `[]`, even though `[]` is exactly what an
    /// un-populated (or wrong-keyed) local store legitimately reads back as.
    func test_syncGroupsPushThenPull_unseededDevice_neverPushesEmptyArray() async {
        let (profileName, localProfileId) = freshIdentity("unseeded")
        defer { cleanup(profileName: profileName, localProfileId: localProfileId) }
        // No PodcastGroup.saveGroups call — local storage for this profile has
        // literally never been written, the sharpest form of "unseeded".

        let spy = SpyGroupsProClient()
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)

        XCTAssertFalse(spy.callOrder.contains("syncGroups"),
                       "An unseeded device must never push — got pushedGroups=\(String(describing: spy.pushedGroups))")
        XCTAssertTrue(spy.callOrder.contains("getGroups"),
                      "The guard must still allow the pull, or the device can never become seeded")
    }

    /// Once the pull above has completed, the SAME empty local state is now a
    /// legitimate push (the device has confirmed the server also has nothing).
    func test_syncGroupsPushThenPull_afterFirstPull_emptyPushIsNoLongerBlocked() async {
        let (profileName, localProfileId) = freshIdentity("seeded")
        defer { cleanup(profileName: profileName, localProfileId: localProfileId) }

        let spy = SpyGroupsProClient()
        spy.groupsToReturn = []   // server also has nothing — a real empty account

        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)
        XCTAssertEqual(spy.callOrder, ["getGroups", "getGroupAssignments"],
                       "First cycle: the read comes first, and an empty device on an empty account has nothing to push")

        // The device now holds a group the server accepted, and the listener then deletes it.
        PodcastGroup.saveGroups([PodcastGroup(id: "g1", name: "Tech", sortOrder: 0)], forProfileId: localProfileId)
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)
        PodcastGroup.saveGroups([], forProfileId: localProfileId)
        spy.callOrder = []
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)
        XCTAssertEqual(spy.callOrder, ["syncGroups", "getGroups", "getGroupAssignments"],
                       "This device has completed a pull, so the guard must not block the empty push")
        XCTAssertEqual(spy.pushedGroups, [])
    }

    // MARK: - Cancellation

    /// A background expiry or a profile switch cancels the sync while a groups request is in flight. Nothing may be written
    /// after that request returns: no confirmed-push base or version, no pull, and no server groups
    /// laid over the local list. The two assignment requests follow the same rule: no assignment base, no change to a
    /// show's group, and no push after a cancelled pull. "getGroups after the push" is the pull that follows a push on a
    /// device that has never read the list: its first read lands, the push lands, and the cancel comes in the pull after it.
    func test_groupsSync_skipsWrites_whenCancelled() async throws {
        let local = [PodcastGroup(id: "g1", name: "Tech", sortOrder: 0)]
        let postPushPull = "getGroups after the push"
        for stage in ["syncGroups", "getGroups", postPushPull, "getGroupAssignments", "syncGroupAssignments"] {
            let (profileName, localProfileId) = freshIdentity("cancel-\(stage)")
            defer {
                cleanup(profileName: profileName, localProfileId: localProfileId)
                UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(localProfileId)")
                UserDefaults.standard.removeObject(forKey: "activeProfileId")
            }
            PodcastGroup.saveGroups(local, forProfileId: localProfileId)
            // A subscribed show in the server's group `s1`, so the assignment step has something to merge and push.
            UserDefaults.standard.set(localProfileId, forKey: "activeProfileId")
            let showUrl = "https://feeds.example.com/\(stage).xml"
            let show = Podcast(url: showUrl, title: stage)
            show.groupId = "s1"
            context.insert(show)
            try context.save()
            manager.associateWithCurrentProfile(url: showUrl)
            manager.loadSubscriptions()

            // The push stage needs a device that has read the list before; on one that has not, the cancelled read comes
            // first (the getGroups stage).
            if stage == "syncGroups" { UserDefaults.standard.set(true, forKey: "groupsPullCompleted_\(profileName)") }
            let spy = SpyGroupsProClient()
            spy.groupsToReturn = [ProGroup(id: "s1", name: "Server", sortOrder: 0, iconName: nil, colorHex: nil)]
            spy.groupsVersionToReturn = 7
            spy.outcomeToReturn = .success(groupsVersion: 7)
            // An empty set reaches the push; a row naming another group would be adopted if the pull were applied.
            spy.assignmentsToReturn = stage == "getGroupAssignments" ? [ProGroupAssignment(podcastUrl: showUrl, groupId: "g1")] : []
            spy.assignmentsVersionToReturn = 3
            spy.cancelDuring = stage == postPushPull ? "getGroups" : stage
            if stage == postPushPull {
                // The first read succeeds; the push lands at version 8; the pull after it (version 7) is the cancelled one.
                spy.cancelDuringGetGroupsCall = 2
                spy.outcomeToReturn = .success(groupsVersion: 8)
            }

            let sync = Task { await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy) }
            await sync.value

            XCTAssertEqual(spy.callOrder.last, stage == postPushPull ? "getGroups" : stage, "\(stage): no request after the cancelled one")
            if stage == postPushPull {
                XCTAssertEqual(spy.callOrder, ["getGroups", "syncGroups", "getGroups"],
                               "\(stage): precondition: the first read and the push landed, and the pull after the push was cancelled")
                XCTAssertEqual(UserDefaults.standard.object(forKey: "groupsVersion_\(profileName)") as? Int64, 8,
                               "\(stage): the push's version stands; the cancelled pull's is not recorded")
            }
            if stage == "syncGroups" || stage == "getGroups" {
                XCTAssertEqual(PodcastGroup.loadGroups(forProfileId: localProfileId).map(\.name), ["Tech"],
                               "\(stage): the server's groups are not applied")
            }
            if stage == "getGroups" {
                XCTAssertFalse(UserDefaults.standard.bool(forKey: "groupsPullCompleted_\(profileName)"),
                               "\(stage): the read is not recorded")
                XCTAssertNil(UserDefaults.standard.object(forKey: "groupsVersion_\(profileName)"), "nor its version")
            }
            if stage == "syncGroups" {
                XCTAssertNil(UserDefaults.standard.data(forKey: "groupsBase_\(profileName)"), "the push is not recorded as confirmed")
                XCTAssertNil(UserDefaults.standard.object(forKey: "groupsVersion_\(profileName)"), "nor its version")
            }
            XCTAssertNil(UserDefaults.standard.object(forKey: "groupAssignmentsBase_\(localProfileId)_\(profileName)"),
                         "\(stage): no assignment base is saved")
            XCTAssertEqual(show.groupId, "s1", "\(stage): no show changes group")
        }
    }

    /// A cancel that lands after the first read's own cancel gate, while the read is being applied, still stops the
    /// push (every step is gated on cancellation). The read is applied and recorded, since it landed; the
    /// push and the pull after it are not sent. The cancel is delivered from the write that marks the read as complete:
    /// `UserDefaults.didChangeNotification` is posted synchronously on the writing thread.
    func test_aCancelThatLandsWhileTheFirstReadIsApplied_pushesNothing() async {
        let (profileName, localProfileId) = freshIdentity("cancel-after-first-read")
        defer { cleanup(profileName: profileName, localProfileId: localProfileId) }
        PodcastGroup.saveGroups([PodcastGroup(id: "g1", name: "Tech", sortOrder: 0)], forProfileId: localProfileId)
        let spy = SpyGroupsProClient()
        spy.groupsToReturn = [ProGroup(id: "s1", name: "Server", sortOrder: 0, iconName: nil, colorHex: nil)]
        spy.groupsVersionToReturn = 4
        let pullMarkKey = "groupsPullCompleted_\(profileName)"
        let cancelBox = CancelBox()
        let observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                              queue: nil) { _ in
            // Posted on the writing thread; the sync's own writes are on the main actor.
            guard Thread.isMainThread else { return }
            if UserDefaults.standard.bool(forKey: pullMarkKey) { cancelBox.task?.cancel() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        cancelBox.task = Task { await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy) }
        await cancelBox.task?.value

        XCTAssertEqual(cancelBox.task?.isCancelled, true, "precondition: the cancel landed")
        XCTAssertTrue(UserDefaults.standard.bool(forKey: pullMarkKey), "precondition: the first read was applied, past its own gate")
        XCTAssertEqual(spy.callOrder, ["getGroups"], "no push, and no pull, after the cancel")
    }

    // MARK: - (b) Base-snapshot dirty check

    func test_syncGroupsPushThenPull_doesNotRepushWhenNothingChangedSinceConfirmedPush() async {
        let (profileName, localProfileId) = freshIdentity("dirtycheck")
        defer { cleanup(profileName: profileName, localProfileId: localProfileId) }
        PodcastGroup.saveGroups(
            [PodcastGroup(id: "g1", name: "Tech", sortOrder: 0, iconName: "desktopcomputer", colorHex: nil)],
            forProfileId: localProfileId
        )

        // The server starts empty and keeps what is pushed, so the first cycle has something to push.
        let spy = SpyGroupsProClient()
        spy.replacesOnPush = true

        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)
        XCTAssertEqual(spy.callOrder.filter { $0 == "syncGroups" }.count, 1, "First cycle must push (nothing confirmed yet)")

        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)
        XCTAssertEqual(spy.callOrder.filter { $0 == "syncGroups" }.count, 1,
                       "Second cycle must NOT push again — local state is identical to the last confirmed push")
    }

    func test_syncGroupsPushThenPull_repushesAfterALocalChange() async {
        let (profileName, localProfileId) = freshIdentity("dirtychange")
        defer { cleanup(profileName: profileName, localProfileId: localProfileId) }
        PodcastGroup.saveGroups(
            [PodcastGroup(id: "g1", name: "Tech", sortOrder: 0)],
            forProfileId: localProfileId
        )

        let spy = SpyGroupsProClient()
        spy.replacesOnPush = true   // the server starts empty and keeps what is pushed
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)
        XCTAssertEqual(spy.callOrder.filter { $0 == "syncGroups" }.count, 1)

        // Local changes — the user renamed the group.
        PodcastGroup.saveGroups(
            [PodcastGroup(id: "g1", name: "Technology", sortOrder: 0)],
            forProfileId: localProfileId
        )
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)
        XCTAssertEqual(spy.callOrder.filter { $0 == "syncGroups" }.count, 2,
                       "A genuine local change must push again even though a push was already confirmed once")
        XCTAssertEqual(spy.pushedGroups?.first?.name, "Technology")
    }

    // MARK: - (d) Decode failure never reads as empty

    func test_syncGroupsPushThenPull_corruptLocalStore_neverPushes_butStillPullsToSelfHeal() async {
        let (profileName, localProfileId) = freshIdentity("corrupt")
        defer { cleanup(profileName: profileName, localProfileId: localProfileId) }
        // Write an undecodable blob directly — simulates storage damage, NOT "no groups".
        UserDefaults.standard.set(Data([0xDE, 0xAD, 0xBE, 0xEF]), forKey: "podcastGroups_\(localProfileId)")
        XCTAssertEqual(PodcastGroup.loadGroupsChecked(forProfileId: localProfileId), .corrupt,
                       "test setup sanity check")

        let spy = SpyGroupsProClient()
        spy.groupsToReturn = [ProGroup(id: "srv1", name: "Recovered", sortOrder: 0, iconName: nil, colorHex: nil)]

        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)

        XCTAssertFalse(spy.callOrder.contains("syncGroups"),
                       "A corrupt local blob must never be read as \"no groups\" and pushed")
        XCTAssertTrue(spy.callOrder.contains("getGroups"), "The pull must still run so the corrupt blob can self-heal")

        let healed = PodcastGroup.loadGroups(forProfileId: localProfileId)
        XCTAssertEqual(healed.map(\.name), ["Recovered"],
                       "The pull's merge must overwrite the corrupt blob with a decodable, valid one")
    }

    // MARK: - Wire contract: 409 version_conflict

    func test_syncGroupsPushThenPull_versionConflict_reMergesFromConflictBody_withoutASecondGET() async {
        let (profileName, localProfileId) = freshIdentity("conflict")
        defer { cleanup(profileName: profileName, localProfileId: localProfileId) }
        PodcastGroup.saveGroups([PodcastGroup(id: "mine", name: "Mine", sortOrder: 0)], forProfileId: localProfileId)

        let spy = SpyGroupsProClient()
        spy.outcomeToReturn = .versionConflict(
            groupsVersion: 9,
            serverGroups: [
                ProGroup(id: "mine", name: "Mine", sortOrder: 0, iconName: nil, colorHex: nil),
                ProGroup(id: "theirs", name: "Theirs", sortOrder: 1, iconName: "star.fill", colorHex: nil)
            ]
        )

        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)

        XCTAssertEqual(spy.callOrder, ["getGroups", "syncGroups", "getGroupAssignments"],
                       "The device's first read, then the push: a version conflict must re-merge from the conflict body, not issue a second GET")
        let local = PodcastGroup.loadGroups(forProfileId: localProfileId)
        XCTAssertTrue(local.contains { $0.name == "Theirs" },
                     "The conflict body's server groups must be merged in immediately")

        // The conflict's version must be remembered as the new baseVersion.
        PodcastGroup.saveGroups(
            [PodcastGroup(id: "mine", name: "Mine (edited)", sortOrder: 0)],
            forProfileId: localProfileId
        )
        spy.outcomeToReturn = .success(groupsVersion: nil)
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)
        XCTAssertEqual(spy.pushedBaseVersions.last ?? nil, 9,
                       "The next push must carry the version the conflict reported, not the stale pre-conflict one")
    }

    // MARK: - Wire contract: 409 empty_replace_refused

    func test_syncGroupsPushThenPull_emptyReplaceRefused_pullsToRecoverInsteadOfRetryingTheWipe() async {
        let (profileName, localProfileId) = freshIdentity("refused")
        defer { cleanup(profileName: profileName, localProfileId: localProfileId) }

        // Seed "has pulled before" so guard (a) lets an empty push attempt through, and a confirmed group the listener then
        // deletes, so the empty list is a change to push.
        PodcastGroup.saveGroups([PodcastGroup(id: "x", name: "Mine", sortOrder: 0)], forProfileId: localProfileId)
        let bootstrap = SpyGroupsProClient()
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: bootstrap)
        PodcastGroup.saveGroups([], forProfileId: localProfileId)

        let spy = SpyGroupsProClient()
        spy.outcomeToReturn = .emptyReplaceRefused(groupsVersion: 4, count: 2)
        spy.groupsToReturn = [
            ProGroup(id: "s1", name: "Server One", sortOrder: 0, iconName: nil, colorHex: nil),
            ProGroup(id: "s2", name: "Server Two", sortOrder: 1, iconName: nil, colorHex: nil)
        ]

        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)

        XCTAssertEqual(spy.callOrder, ["syncGroups", "getGroups", "getGroupAssignments"],
                       "An empty-replace refusal must fall through to the pull so the server's groups can be adopted")
        let local = PodcastGroup.loadGroups(forProfileId: localProfileId)
        XCTAssertEqual(Set(local.map(\.name)), ["Server One", "Server Two"],
                       "The server's groups must be recovered rather than the refused wipe being retried")
    }

    // MARK: - allowEmpty: only the deliberate-delete-last-group intent may set it

    func test_syncGroupsPushThenPull_routinePush_neverSendsAllowEmptyTrue() async {
        let (profileName, localProfileId) = freshIdentity("routine")
        defer { cleanup(profileName: profileName, localProfileId: localProfileId) }
        PodcastGroup.saveGroups([PodcastGroup(id: "g1", name: "Tech", sortOrder: 0)], forProfileId: localProfileId)

        let spy = SpyGroupsProClient()
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)

        XCTAssertEqual(spy.pushedAllowEmptyValues, [false],
                       "The routine orchestrator push must never assert allowEmpty on its own")
    }

    func test_syncGroupsPushThenPull_deliberateEmptyIntent_sendsAllowEmptyTrue_andClearsAfterSuccess() async {
        let (profileName, localProfileId) = freshIdentity("deliberate")
        defer { cleanup(profileName: profileName, localProfileId: localProfileId) }

        // Cycle 1: seed a group and confirm it, so this device is "seeded" (guard a satisfied).
        PodcastGroup.saveGroups([PodcastGroup(id: "g1", name: "Tech", sortOrder: 0)], forProfileId: localProfileId)
        let spy = SpyGroupsProClient()
        spy.groupsToReturn = [ProGroup(id: "g1", name: "Tech", sortOrder: 0, iconName: nil, colorHex: nil)]
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)

        // Cycle 2: the user deletes their last group via ManageGroupsView, which
        // records the deliberate-empty intent, THEN the orchestrator's next sync runs.
        PodcastGroup.saveGroups([], forProfileId: localProfileId)
        manager.recordGroupsDeliberatelyEmptied(profileId: localProfileId)
        spy.groupsToReturn = []
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)
        XCTAssertEqual(spy.pushedAllowEmptyValues.last, true,
                       "A durably recorded deliberate-empty intent must be the ONLY thing that sets allowEmpty: true")

        // Cycle 3: local changes again (non-empty) — the cleared flag must not
        // leak `allowEmpty: true` into an unrelated later push.
        PodcastGroup.saveGroups([PodcastGroup(id: "g2", name: "Comedy", sortOrder: 0)], forProfileId: localProfileId)
        spy.groupsToReturn = [ProGroup(id: "g2", name: "Comedy", sortOrder: 0, iconName: nil, colorHex: nil)]
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: spy)
        XCTAssertEqual(spy.pushedAllowEmptyValues.last, false,
                       "allowEmpty must be cleared after the deliberate-empty push succeeds — it is not a sticky field")
    }
}

// MARK: - Group sync is Pro in both directions

/// `POST /groups/sync` answers 402 to a free
/// account since a server update, and so does `GET /groups`. A non-Pro account sends
/// neither — not the push, and not the pull, which without the push before it would
/// apply the server's copy over a local edit the server was never sent. After a 402 the
/// device stops instead of re-sending every tick. Local groups keep working throughout,
/// and a group edited while free is pushed once the account is Pro again.
///
/// `GET /groups/assignments` and `POST /groups/assignments/sync` are Pro-only the same way,
/// and the assignment step runs only past a confirmed groups pull, so a free account sends neither
/// (`test_freeAccount_sendsNoGroupAssignmentRequest`).
@MainActor
final class FreeTierGroupsWriteGateTests: XCTestCase {

    private var container: ModelContainer!
    private var manager: PodcastManager!
    private var suiteName: String?
    private var settings: SettingsManager!

    override func setUp() async throws {
        try await super.setUp()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        manager = PodcastManager(modelContext: container.mainContext)
        resetTier()
    }

    override func tearDown() async throws {
        if let suiteName { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        manager = nil
        container = nil
        try await super.tearDown()
    }

    /// A fresh, tier-less verdict store — also run between table rows.
    private func resetTier() {
        if let suiteName { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let name = "FreeTierGroupsWriteGateTests.\(UUID().uuidString)"
        suiteName = name
        settings = SettingsManager(defaults: UserDefaults(suiteName: name)!)
        manager.settingsManager = settings
    }

    private func freshIdentity(_ label: String) -> (profileName: String, localProfileId: String) {
        let suffix = UUID().uuidString
        return ("wire-free-\(label)-\(suffix)", "local-free-\(label)-\(suffix)")
    }

    private func cleanup(profileName: String, localProfileId: String) {
        UserDefaults.standard.removeObject(forKey: "podcastGroups_\(localProfileId)")
        UserDefaults.standard.removeObject(forKey: "groupsBase_\(profileName)")
        UserDefaults.standard.removeObject(forKey: "groupsPullCompleted_\(profileName)")
        UserDefaults.standard.removeObject(forKey: "groupsVersion_\(profileName)")
        UserDefaults.standard.removeObject(forKey: "groupsStateOwner_\(profileName)")
        UserDefaults.standard.removeObject(forKey: "groupsSeenFromServer_\(localProfileId)_\(profileName)")
        UserDefaults.standard.removeObject(forKey: "groupsDeliberatelyEmptied_\(localProfileId)")
        UserDefaults.standard.removeObject(forKey: "groupAssignmentsBase_\(localProfileId)_\(profileName)")
        UserDefaults.standard.removeObject(forKey: "groupAssignmentsDeliberatelyEmptied_\(localProfileId)")
    }

    // MARK: - Nothing is sent unless the account may sync groups

    func test_syncGroupsPushThenPull_sendsNothing_unlessTheAccountMaySyncGroups() async {
        let rows: [(name: String, verdict: Bool?, settingsGated: Bool, queueGated: Bool, mayWrite: Bool)] = [
            ("server says free", false, false, false, false),
            ("settings read 402'd, verdict unknown", nil, true, false, false),
            ("queue read 402'd, verdict unknown", nil, false, true, false),
            ("verdict unknown, never gated", nil, false, false, true),
            ("server says Pro", true, false, false, true),
        ]
        for row in rows {
            resetTier()
            let (profileName, localProfileId) = freshIdentity("tier")
            defer { cleanup(profileName: profileName, localProfileId: localProfileId) }
            PodcastGroup.saveGroups([PodcastGroup(id: "g1", name: "Tech", sortOrder: 0)], forProfileId: localProfileId)
            if let verdict = row.verdict { settings.recordProVerdict(isPro: verdict) }
            settings.proSettingsReadGated = row.settingsGated
            settings.proQueueReadGated = row.queueGated
            let server = TieredGroupsServer(isPro: row.mayWrite)

            await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: server)

            if row.mayWrite {
                XCTAssertEqual(server.requests, ["getGroups", "syncGroups", "getGroups", "getGroupAssignments"],
                               "\(row.name): the device's first read, then push-then-pull")
            } else {
                XCTAssertEqual(server.requests, [],
                               "\(row.name): a free account must send neither POST /groups/sync nor GET /groups")
                XCTAssertEqual(PodcastGroup.loadGroups(forProfileId: localProfileId).map(\.name), ["Tech"],
                               "\(row.name): local groups keep working")
            }
        }
    }

    // MARK: - A free account sends no assignment request

    /// A show in a folder on a free account: neither `GET /groups/assignments` nor `POST /groups/assignments/sync` goes
    /// out, on the tier the server already said is free and on the first tick that learns it from a 402.
    func test_freeAccount_sendsNoGroupAssignmentRequest() async throws {
        for verdictKnown in [true, false] {
            resetTier()
            let (profileName, localProfileId) = freshIdentity("free-assignments")
            defer {
                cleanup(profileName: profileName, localProfileId: localProfileId)
                UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(localProfileId)")
                UserDefaults.standard.removeObject(forKey: "activeProfileId")
            }
            PodcastGroup.saveGroups([PodcastGroup(id: "g1", name: "Tech", sortOrder: 0)], forProfileId: localProfileId)
            UserDefaults.standard.set(localProfileId, forKey: "activeProfileId")
            let url = "https://feeds.example.com/free.xml"
            let show = Podcast(url: url, title: "Free")
            show.groupId = "g1"
            container.mainContext.insert(show)
            try container.mainContext.save()
            manager.associateWithCurrentProfile(url: url)
            manager.loadSubscriptions()
            if verdictKnown { settings.recordProVerdict(isPro: false) }
            let server = TieredGroupsServer(isPro: false)

            await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: server)
            await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: server)

            XCTAssertEqual(server.requests.filter { $0.contains("Assignment") }, [],
                           "verdict known: \(verdictKnown): a free account sends no assignment request")
            XCTAssertEqual(show.groupId, "g1", "verdict known: \(verdictKnown): the show stays in its folder")
            XCTAssertNil(UserDefaults.standard.object(forKey: "groupAssignmentsBase_\(localProfileId)_\(profileName)"),
                         "verdict known: \(verdictKnown): nothing was settled, so no base")
        }
    }

    // MARK: - A 402 stops it; it does not re-send every tick

    /// One 402 — on the push or on the pull — is the server's verdict. The
    /// next tick sends nothing, and a group that did not go out stays dirty.
    func test_a402OnThePushOrThePull_stopsFurtherGroupRequests() async {
        // `proForRequests`: how many requests the account answers as Pro before it lapses (0: free from the start).
        let rows: [(name: String, localGroups: [PodcastGroup], hasReadBefore: Bool, proForRequests: Int, firstTick: [String])] = [
            // Unconfirmed local groups on a device that has read the list before: push first; a failed push skips the pull.
            ("POST /groups/sync 402'd", [PodcastGroup(id: "g1", name: "Tech", sortOrder: 0)], true, 0, ["syncGroups"]),
            // A device that has never read the list reads it before any push.
            ("GET /groups 402'd", [PodcastGroup(id: "g1", name: "Tech", sortOrder: 0)], false, 0, ["getGroups"]),
            // The first read and the push land, and the pull after the push answers 402.
            ("GET /groups after the push 402'd", [PodcastGroup(id: "g1", name: "Tech", sortOrder: 0)], false, 2,
             ["getGroups", "syncGroups", "getGroups"]),
        ]
        for row in rows {
            resetTier()
            let (profileName, localProfileId) = freshIdentity("402")
            defer { cleanup(profileName: profileName, localProfileId: localProfileId) }
            if !row.localGroups.isEmpty { PodcastGroup.saveGroups(row.localGroups, forProfileId: localProfileId) }
            if row.hasReadBefore { UserDefaults.standard.set(true, forKey: "groupsPullCompleted_\(profileName)") }
            let server = TieredGroupsServer(isPro: row.proForRequests > 0)
            server.lapsesAfterRequests = row.proForRequests > 0 ? row.proForRequests : nil

            await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: server)
            XCTAssertEqual(server.requests, row.firstTick, "\(row.name): first tick")
            XCTAssertEqual(settings.proServerVerdict, false, "\(row.name): a 402 is the server's verdict")

            await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: server)
            XCTAssertEqual(server.requests, row.firstTick, "\(row.name): the next tick must send nothing")
        }
    }

    // MARK: - Scenario: a group edited while free is pushed after the upgrade

    /// Scenario: Pro period (the group is pushed and confirmed) → lapse → the user renames
    /// the group while free → no request → the account is Pro again → the next sync pushes
    /// the rename, and the pull that follows it does not undo it.
    func test_Scenario_aGroupRenamedWhileFree_isPushedAfterUpgrade_andSurvivesThePull() async {
        let (profileName, localProfileId) = freshIdentity("scenario")
        defer { cleanup(profileName: profileName, localProfileId: localProfileId) }
        let server = TieredGroupsServer(isPro: true)

        PodcastGroup.saveGroups([PodcastGroup(id: "g1", name: "Tech", sortOrder: 0)], forProfileId: localProfileId)
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: server)
        XCTAssertEqual(server.groups.map(\.name), ["Tech"], "precondition: the Pro period confirmed the group")

        // The account lapses; the user renames the group while free.
        server.isPro = false
        settings.recordProVerdict(isPro: false)
        PodcastGroup.saveGroups([PodcastGroup(id: "g1", name: "Technology", sortOrder: 0)], forProfileId: localProfileId)
        let proPeriodRequests = server.requests.count
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: server)
        XCTAssertEqual(server.requests.count, proPeriodRequests, "no group request while free")

        // Pro again.
        server.isPro = true
        settings.recordProVerdict(isPro: true)
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: server)

        XCTAssertEqual(server.groups.map(\.name), ["Technology"], "the first Pro sync must push the rename")
        XCTAssertEqual(PodcastGroup.loadGroups(forProfileId: localProfileId).map(\.name), ["Technology"],
                       "the rename survives the pull")
    }
}

/// A groups server with an account tier: every request from a free account answers
/// 402. A Pro push replaces the server's list, so the pull after it returns what was
/// pushed, as the real server does.
// Concurrency-safety: `GroupsSyncCapable` is `Sendable`, but this fake is only ever driven by one test at
// a time, and `syncGroupsPushThenPull` awaits each call to completion before the test reads or changes
// `isPro`, `groups` or `requests` again, so one task touches the state at any moment.
private final class TieredGroupsServer: GroupsSyncCapable, @unchecked Sendable {
    var isPro: Bool
    private(set) var groups: [ProGroup] = []
    private(set) var assignments: [ProGroupAssignment] = []
    private(set) var requests: [String] = []
    private var version: Int64 = 1
    /// Independent of `version`: a group write must not invalidate an assignments version.
    private var assignmentsVersion: Int64 = 1

    /// Once this many requests have been answered, the account is free: every later request answers 402.
    var lapsesAfterRequests: Int?

    init(isPro: Bool) { self.isPro = isPro }

    private func lapseIfDue() {
        if let lapsesAfterRequests, requests.count > lapsesAfterRequests { isPro = false }
    }

    func syncGroups(
        profileName: String,
        groups: [ProGroup],
        baseVersion: Int64?,
        allowEmpty: Bool
    ) async throws -> GroupsSyncOutcome {
        requests.append("syncGroups")
        lapseIfDue()
        guard isPro else { throw YourPodsProError.subscriptionRequired(nil) }
        self.groups = groups
        version += 1
        return .success(groupsVersion: version)
    }

    func getGroups(profileName: String) async throws -> ProGroupsResponse? {
        requests.append("getGroups")
        lapseIfDue()
        guard isPro else { throw YourPodsProError.subscriptionRequired(nil) }
        return ProGroupsResponse(profileName: profileName, groups: groups,
                                 timestamp: "2026-09-25T00:00:00Z", groupsVersion: version)
    }

    func getGroupAssignments(profileName: String) async throws -> ProGroupAssignmentsResponse? {
        requests.append("getGroupAssignments")
        lapseIfDue()
        guard isPro else { throw YourPodsProError.subscriptionRequired(nil) }
        return ProGroupAssignmentsResponse(profileName: profileName, assignments: assignments,
                                           timestamp: "2026-09-25T00:00:00Z", assignmentsVersion: assignmentsVersion)
    }

    func syncGroupAssignments(
        profileName: String,
        assignments: [ProGroupAssignment],
        baseVersion: Int64,
        allowEmpty: Bool
    ) async throws -> GroupAssignmentsSyncOutcome {
        requests.append("syncGroupAssignments")
        lapseIfDue()
        guard isPro else { throw YourPodsProError.subscriptionRequired(nil) }
        self.assignments = assignments
        assignmentsVersion += 1
        return .success(assignmentsVersion: assignmentsVersion)
    }
}

// MARK: - Spy Client for Order Testing

/// Records which groups methods were called and in which order.
/// Used by `GroupsSyncOrderTests` and the groups sync hardening tests below.
// Concurrency-safety: `GroupsSyncCapable` is `Sendable`, but each test builds its own spy and
// `syncGroupsPushThenPull` awaits every call to completion before the test reads or changes the spy's
// properties again, so one task touches the state at any moment.
final class SpyGroupsProClient: GroupsSyncCapable, @unchecked Sendable {
    var callOrder: [String] = []
    var pushedGroups: [ProGroup]?
    var groupsToReturn: [ProGroup] = []
    /// The list the nth `getGroups` call (1-based) answers instead of `groupsToReturn`: a server that changes between a read
    /// and the next one, e.g. a folder made on the web between the read before a push and the read that confirms its conflict.
    var groupsToReturnForGetCall: [Int: [ProGroup]] = [:]
    var groupsVersionToReturn: Int64?
    /// Every profileName this client was addressed with, push then pull.
    var pushedProfileNames: [String] = []
    /// Every `baseVersion` a push carried, in call order.
    var pushedBaseVersions: [Int64?] = []
    /// Every `allowEmpty` a push carried, in call order — the groups wire-contract
    /// assertion point: the routine orchestrator push must never send `true`
    /// unless `syncGroupsPushThenPull` is honouring a deliberate-empty intent.
    var pushedAllowEmptyValues: [Bool] = []
    /// The outcome `syncGroups` returns — tests override this to drive
    /// `PodcastManager.syncGroupsPushThenPull` through the 409 branches.
    var outcomeToReturn: GroupsSyncOutcome = .success(groupsVersion: nil)
    /// Set to force `getGroups` to throw, e.g. to test that a failed pull never
    /// masquerades as an empty server state.
    var getGroupsError: Error?
    /// Set to make `getGroups` answer `nil`, as `YourPodsProClient.getGroups` does for a 2xx body it cannot decode.
    var groupsResponseIsUndecodable = false
    /// The request ("syncGroups", "getGroups", "getGroupAssignments" or "syncGroupAssignments") during which the calling task is cancelled, as a background expiry
    /// would while it is in flight. The request still answers.
    var cancelDuring: String?
    /// With `cancelDuring == "getGroups"`: the one `getGroups` call (1-based) during which the task is cancelled, e.g. 2 for the
    /// pull after a push on a device whose first read came first. Nil cancels during every one.
    var cancelDuringGetGroupsCall: Int?
    /// Set to force `syncGroups` to throw after it is recorded, e.g. a transport failure on the groups push.
    var syncGroupsError: Error?
    /// Set to make the spy behave as the server does: a push is a full replace of `groupsToReturn`, which
    /// a later `getGroups` answers. A push without `baseVersion` replaces unconditionally, so a versionless push visibly wipes
    /// every group it omits; one whose `baseVersion` is not `groupsVersionToReturn` answers `version_conflict` with the
    /// server's list; an empty push without `allowEmpty` over a non-empty list answers `empty_replace_refused`. An accepted
    /// push bumps the version. `outcomeToReturn` is ignored while this is set.
    var replacesOnPush = false

    // MARK: Assignments (the second writer)

    /// What `getGroupAssignments` answers. Nil (the default) answers `nil`, as a response the client could not decode.
    var assignmentsToReturn: [ProGroupAssignment]?
    /// The `assignmentsVersion` the pull carries. Nil answers a body without one.
    var assignmentsVersionToReturn: Int64?
    /// What `syncGroupAssignments` answers, one per call in order. Once spent it answers `.success`.
    var assignmentOutcomes: [GroupAssignmentsSyncOutcome] = []
    /// Every push's rows, `baseVersion` and `allowEmpty`, in call order.
    var pushedAssignments: [[ProGroupAssignment]] = []
    var pushedAssignmentBaseVersions: [Int64] = []
    var pushedAssignmentAllowEmpty: [Bool] = []
    /// Set to force `getGroupAssignments` to throw.
    var getGroupAssignmentsError: Error?
    /// Set to force `syncGroupAssignments` to throw after it is recorded, e.g. a transport failure on the push.
    var syncGroupAssignmentsError: Error?
    /// Runs on the main actor while a `syncGroupAssignments` push is in flight, before it answers: where a person can act
    /// during the request.
    var duringAssignmentPush: (@MainActor @Sendable () -> Void)?
    var duringAssignmentPull: (@MainActor @Sendable () async throws -> Void)?

    func syncGroups(
        profileName: String,
        groups: [ProGroup],
        baseVersion: Int64?,
        allowEmpty: Bool
    ) async throws -> GroupsSyncOutcome {
        callOrder.append("syncGroups")
        pushedProfileNames.append(profileName)
        pushedGroups = groups
        pushedBaseVersions.append(baseVersion)
        pushedAllowEmptyValues.append(allowEmpty)
        if cancelDuring == "syncGroups" { withUnsafeCurrentTask { $0?.cancel() } }
        if let syncGroupsError { throw syncGroupsError }
        guard replacesOnPush else { return outcomeToReturn }
        let current = groupsVersionToReturn ?? 0
        if let baseVersion, baseVersion != current {
            return .versionConflict(groupsVersion: current, serverGroups: groupsToReturn)
        }
        if groups.isEmpty, !allowEmpty, !groupsToReturn.isEmpty {
            return .emptyReplaceRefused(groupsVersion: current, count: groupsToReturn.count)
        }
        groupsToReturn = groups
        groupsVersionToReturn = current + 1
        return .success(groupsVersion: current + 1)
    }

    func getGroups(profileName: String) async throws -> ProGroupsResponse? {
        callOrder.append("getGroups")
        pushedProfileNames.append(profileName)
        if cancelDuring == "getGroups",
           cancelDuringGetGroupsCall.map({ $0 == callOrder.filter { $0 == "getGroups" }.count }) ?? true {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        if let getGroupsError { throw getGroupsError }
        if groupsResponseIsUndecodable { return nil }
        let getCall = callOrder.filter { $0 == "getGroups" }.count
        return ProGroupsResponse(
            profileName: profileName,
            groups: groupsToReturnForGetCall[getCall] ?? groupsToReturn,
            timestamp: "2026-04-16T00:00:00Z",
            groupsVersion: groupsVersionToReturn
        )
    }

    func getGroupAssignments(profileName: String) async throws -> ProGroupAssignmentsResponse? {
        callOrder.append("getGroupAssignments")
        if cancelDuring == "getGroupAssignments" { withUnsafeCurrentTask { $0?.cancel() } }
        if let getGroupAssignmentsError { throw getGroupAssignmentsError }
        if let duringAssignmentPull { try await duringAssignmentPull() }
        guard let assignmentsToReturn else { return nil }
        return ProGroupAssignmentsResponse(
            profileName: profileName,
            assignments: assignmentsToReturn,
            timestamp: "2026-04-16T00:00:00Z",
            assignmentsVersion: assignmentsVersionToReturn
        )
    }

    func syncGroupAssignments(
        profileName: String,
        assignments: [ProGroupAssignment],
        baseVersion: Int64,
        allowEmpty: Bool
    ) async throws -> GroupAssignmentsSyncOutcome {
        callOrder.append("syncGroupAssignments")
        pushedAssignments.append(assignments)
        pushedAssignmentBaseVersions.append(baseVersion)
        pushedAssignmentAllowEmpty.append(allowEmpty)
        if cancelDuring == "syncGroupAssignments" { withUnsafeCurrentTask { $0?.cancel() } }
        if let duringAssignmentPush { await MainActor.run { duringAssignmentPush() } }
        if let syncGroupAssignmentsError { throw syncGroupAssignmentsError }
        return assignmentOutcomes.isEmpty ? .success(assignmentsVersion: nil) : assignmentOutcomes.removeFirst()
    }
}

import SwiftData
import XCTest
@testable import YourPods

/// A queue pull that sends `enrich=cached` gets rows whose feed-derived
/// `duration` and `pubDate` are ABSENT unless the server read that episode's feed in the last 10 minutes. The contract binds the
/// client: an absent key is "not known here", never zero and never a change, and what the device already holds stays.
///
/// What this app does with a pulled row is the reason these tests exist. They run the server's own fixture
/// (`queue-enrich-cached-response.json`, vendored byte for byte) through the path a pull takes (`ProQueueResponse` decode,
/// `QueueSyncItem`, then `PlayerManager.syncQueueWithServer()`) and pin where a duration comes from at each place a pulled row
/// becomes, or merges into, a `QueueItem`:
///
/// - a row both sides hold keeps the local `QueueItem` (Step 2a changes only its position), so its duration is untouched;
/// - a row only the server holds takes the local `Episode`'s duration first, else the pulled one, else none (no invented 0);
/// - the adopt after the push, or after a skipped push, reads the same way (`local ?? pulled ?? twin`).
///
/// The client never reads `pubDate` or `nowPlaying` off a queue row (`ProQueueItem` has neither), and every rebuild takes its
/// `pubDate` from the local episode or leaves it nil, so there is nothing for an absent `pubDate` to overwrite.
///
/// `ProQueueItem` reads the wire's `durationSec` (the playback state's length, which `enrich` does not touch) BEFORE `duration`
/// (the feed's). A cold row that has a playback state therefore still carries a duration into the model. That precedence predates
/// `enrich` and is pinned here as it is, not as a recommendation.
@MainActor
final class QueueEnrichCachedTests: XCTestCase {

    private static let warmGuid = "ep-412"
    private static let coldGuid = "ns-88"
    private static let warmAudio = "https://cdn.example.com/412.mp3"
    private static let coldAudio = "https://cdn.example.com/night-shift-88.mp3"
    private static let coldFeed = "https://feeds.example.com/night-shift.xml"

    private let testProfileId = "test-profile-queue-enrich-cached"
    private let stateKeys = ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "proQueueVersion",
                             "hasCompletedInitialQueuePull", "proQueueSyncCompleted", PlayerManager.proQueueSyncServerGuidsKey]
    private var savedProfileId: String?

    private var container: ModelContainer?
    private var podcastManager: PodcastManager?

    override func setUp() async throws {
        try await super.setUp()
        savedProfileId = UserDefaults.standard.string(forKey: "activeProfileId")
        stateKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    override func tearDown() async throws {
        stateKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(testProfileId)")
        if let savedProfileId {
            UserDefaults.standard.set(savedProfileId, forKey: "activeProfileId")
        } else {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
        }
        podcastManager = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - The fixture, read the way a pull reads it

    /// The fixture's two rows (warm `ep-412`, cold `ns-88`) as `QueueSyncItem`s: the bytes, with the named keys removed from each
    /// row, decoded the way the client decodes a queue body.
    private func pulledRows(warmWithout: Set<String> = [], coldWithout: Set<String> = []) throws -> [QueueSyncItem] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "queue-enrich-cached-response", withExtension: "json"))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var rows = try XCTUnwrap(object["queue"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["episodeGuid"] as? String }, [Self.warmGuid, Self.coldGuid], "the fixture's rows")
        rows[0] = rows[0].filter { !warmWithout.contains($0.key) }
        rows[1] = rows[1].filter { !coldWithout.contains($0.key) }
        object["queue"] = rows
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase   // as `YourPodsProClient.init` configures its own
        let response = try decoder.decode(ProQueueResponse.self, from: JSONSerialization.data(withJSONObject: object))
        return response.queue.compactMap(QueueSyncItem.init)
    }

    // MARK: - Reading an absent key

    func test_EDGE_aRowWithNoDurationKey_readsNoDuration_neverZero() throws {
        let rows: [(name: String, members: String, expected: Double?)] = [
            ("neither key (a cold row with no playback state)", "", nil),
            ("`duration` null", #","duration":null"#, nil),
            ("`durationSec` null", #","durationSec":null"#, nil),
            ("the feed's duration alone (a warm row)", #","duration":3600"#, 3600),
            ("the playback state's length alone (a cold row)", #","durationSec":2700"#, 2700),
            ("both keys: the playback state's length is read first, as before enrich", #","duration":3600,"durationSec":2700"#, 2700),
            ("`pubDate` and `nowPlaying` are not read, whatever they say", #","duration":3600,"pubDate":"2026-10-05T07:00:00Z","nowPlaying":true"#, 3600),
        ]
        for row in rows {
            let body = #"{"queue":[{"podcastUrl":"https://f.example/a.xml","episodeUrl":"https://f.example/a.mp3","sortOrder":1\#(row.members)}]}"#
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let items = try decoder.decode(ProQueueResponse.self, from: Data(body.utf8)).queue.compactMap(QueueSyncItem.init)
            XCTAssertEqual(items.count, 1, row.name)
            XCTAssertEqual(items.first?.durationSec, row.expected, row.name)
        }
    }

    // MARK: - The merge

    private func localRow(_ guid: String, audio: String, feed: String, duration: Int?, position: Int = 0) -> QueueItem {
        QueueItem(id: guid, title: "Local \(guid)", podcastTitle: "Local show", audioUrl: audio, artworkUrl: nil,
                  durationSeconds: duration, positionSeconds: position, podcastUrl: feed, pubDate: nil)
    }

    /// A plain local row, present so the sync is not a fresh-device adopt.
    private func filler() -> QueueItem {
        localRow("filler", audio: "https://cdn.example.com/filler.mp3", feed: "https://feeds.example.com/filler.xml", duration: 600)
    }

    /// One `syncQueueWithServer()` against a server that answers `pulled` to the pull and the same rows to the push. The rows
    /// carry no duration the test did not choose, so what comes back is the merge's, not an echo of what it pushed.
    private func sync(local: [QueueItem], pulled: [QueueSyncItem]) async -> (queue: [QueueItem], pushed: [QueueSyncItem]) {
        let spy = QueueFlowSpy()
        await spy.setServerQueue(pulled)
        await spy.setSyncResponse(pulled)
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        player.podcastManager = podcastManager
        player.setSyncClient(spy, deviceId: "test-device")
        audio.replaceQueue(local)
        await player.syncQueueWithServer()
        player.cancelInFlightPlaybackSync()
        return (audio.queue, await spy.syncedQueueItems)
    }

    func test_aRowBothSidesHold_keepsItsLocalDuration_whenThePulledRowHasNone() async throws {
        let rows: [(name: String, local: Int?, expected: Int?)] = [
            ("a known local duration survives a pulled row without one", 3000, 3000),
            ("EDGE: a local row with no duration stays without one, never 0", nil, nil),
        ]
        for row in rows {
            stateKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
            // The cold row as `enrich=cached` serves it for an episode with no playback state: no feed duration, no length.
            let pulled = try pulledRows(coldWithout: ["durationSec"])
            XCTAssertNil(pulled.last?.durationSec, row.name)
            let cold = localRow(Self.coldGuid, audio: Self.coldAudio, feed: Self.coldFeed, duration: row.local, position: 610)

            let result = await sync(local: [cold, filler()], pulled: pulled)

            let merged = try XCTUnwrap(result.queue.first { $0.id == Self.coldGuid }, row.name)
            XCTAssertEqual(merged.durationSeconds, row.expected, "[\(row.name)] the row Up Next shows")
            let pushed = try XCTUnwrap(result.pushed.first { $0.episodeGuid == Self.coldGuid }, row.name)
            XCTAssertEqual(pushed.durationSec, row.expected.map(Double.init), "[\(row.name)] the row the merge handed to the push")
        }
    }

    func test_aRowOnlyTheServerHolds_showsTheDurationItWasGiven_andNoneWhenItWasGivenNone() async throws {
        enum Entry: String, CaseIterable { case freshDevice = "fresh-device adopt", midQueue = "merge beside a local row" }
        let rows: [(name: String, warmWithout: Set<String>, coldWithout: Set<String>, warm: Int?, cold: Int?)] = [
            ("the fixture as served: the warm row's feed duration, the cold row's playback-state length",
             [], [], 3600, 2700),
            ("a cold row with neither shows none, never 0", [], ["durationSec"], 3600, nil),
            ("EDGE: a warm row that lost its duration shows none", ["duration"], ["durationSec"], nil, nil),
        ]
        for entry in Entry.allCases {
            for row in rows {
                stateKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
                let pulled = try pulledRows(warmWithout: row.warmWithout, coldWithout: row.coldWithout)

                let result = await sync(local: entry == .freshDevice ? [] : [filler()], pulled: pulled)

                let label = "[\(entry.rawValue)] \(row.name)"
                XCTAssertEqual(result.queue.first { $0.id == Self.warmGuid }?.durationSeconds, row.warm, "\(label): warm row")
                XCTAssertEqual(result.queue.first { $0.id == Self.coldGuid }?.durationSeconds, row.cold, "\(label): cold row")
                XCTAssertNotNil(result.queue.first { $0.id == Self.coldGuid }, "\(label): the cold row arrived")
            }
        }
    }

    /// A row only the server holds takes the duration of the `Episode` this device already has, whatever the pulled row says, at
    /// every place such a row is built: the fresh-device adopt into an empty Up Next (`buildQueueItemFromSyncItem`), and the merge
    /// beside a local row (Step 2b, then the Step 4 adopt). The fresh-device entry is the first look a new install or a Pro
    /// sign-in gets at a synced queue, and it runs after the RSS refresh has already put the episodes' durations on the device.
    func test_aRowOnlyTheServerHolds_takesTheDurationOfTheEpisodeThisDeviceHolds() async throws {
        enum Entry: String, CaseIterable { case freshDevice = "fresh-device adopt", midQueue = "merge beside a local row" }
        let rows: [(name: String, coldWithout: Set<String>)] = [
            ("a pulled row with no duration", ["durationSec"]),
            ("a pulled row with the playback state's length", []),
        ]
        for entry in Entry.allCases {
            for row in rows {
                stateKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
                makeWorldWithColdEpisode(duration: 3000)
                let pulled = try pulledRows(coldWithout: row.coldWithout)

                let result = await sync(local: entry == .freshDevice ? [] : [filler()], pulled: pulled)

                XCTAssertEqual(result.queue.first { $0.id == Self.coldGuid }?.durationSeconds, 3000, "[\(entry.rawValue)] \(row.name)")
            }
        }
    }

    /// Scenario: with nothing changed since the last sync, the next one skips its push ("merged queue equals the pulled server queue")
    /// and adopts the pulled rows themselves. Every row is then a cold one, and Up Next must keep the duration it showed.
    func test_Scenario_aSyncThatSkipsItsPush_keepsTheDurationsUpNextShowed() async throws {
        let pulled = try pulledRows(coldWithout: ["durationSec"]).filter { $0.episodeGuid == Self.coldGuid }
        let spy = QueueFlowSpy()
        await spy.setServerQueue(pulled)
        await spy.setSyncResponse(pulled)
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        player.setSyncClient(spy, deviceId: "test-device")
        audio.replaceQueue([localRow(Self.coldGuid, audio: Self.coldAudio, feed: Self.coldFeed, duration: 3000, position: 610)])

        await player.syncQueueWithServer()
        let afterFirst = await spy.callOrder.filter { $0 == "syncQueue" }.count
        XCTAssertEqual(afterFirst, 1, "precondition: the first sync pushes")
        await player.syncQueueWithServer()
        let afterSecond = await spy.callOrder.filter { $0 == "syncQueue" }.count
        player.cancelInFlightPlaybackSync()

        XCTAssertEqual(afterSecond, 1, "the second sync found the server holding exactly this queue and skipped its push")
        XCTAssertEqual(audio.queue.map(\.id), [Self.coldGuid])
        XCTAssertEqual(audio.queue.first?.durationSeconds, 3000, "adopting a cold row did not wipe the duration the row had")
    }

    // MARK: - A world with a library

    /// A subscribed show whose episode `ns-88` this device already holds, with a duration of its own.
    private func makeWorldWithColdEpisode(duration: Int) {
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        guard let made = try? ModelContainer(for: Podcast.self, Episode.self, configurations: config) else {
            XCTFail("could not make an in-memory store")
            return
        }
        container = made
        let context = made.mainContext
        let manager = PodcastManager(modelContext: context)
        let podcast = Podcast(url: Self.coldFeed, title: "Night Shift")
        context.insert(podcast)
        context.insert(Episode(guid: Self.coldGuid, title: "88: Graveyard Hours", audioUrl: Self.coldAudio,
                               durationSeconds: duration, podcast: podcast))
        do { try context.save() } catch { XCTFail("could not save the fixture library: \(error)") }
        manager.loadSubscriptions()
        podcastManager = manager
    }
}

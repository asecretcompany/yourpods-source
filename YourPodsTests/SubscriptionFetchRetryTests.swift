import XCTest
import SwiftData
@testable import YourPods

/// A show the gPodder delta added but this device failed to fetch or store comes back.
///
/// gPodder is a delta client, so a show listed once in `delta.add` is never listed again. `syncSubscriptionsBody`
/// advanced the cursor whether or not the show arrived: a feed that was down for one sync, or a store write the
/// system declined, lost the show until the user ran Force Pull. The show is now remembered under
/// `pendingSubscriptionFetches_<profile>` and retried on later syncs. The cursor still advances, so a removal in
/// the same delta is applied once and never replayed.
@MainActor
final class SubscriptionFetchRetryTests: XCTestCase {

    private let profileId = "test-sub-fetch-retry"
    private let showA = "https://a.example.com/feed.xml"
    private let showB = "https://b.example.com/feed.xml"

    private var container: ModelContainer!
    private var context: ModelContext!
    private var feeds: ScriptedFeedFetcher!
    private var manager: PodcastManager!
    private var savedGuard: SuspensionGuard!

    override func setUp() async throws {
        try await super.setUp()
        savedGuard = SuspensionGuard.shared
        clearTestDefaults()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        feeds = ScriptedFeedFetcher()
        manager = PodcastManager(modelContext: context, feedFetcher: feeds)
        manager.setProbeForSubscriptionStep(into: feeds)
    }

    override func tearDown() async throws {
        SuspensionGuard.shared = savedGuard
        savedGuard = nil
        clearTestDefaults()
        manager = nil
        feeds = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId", "subscriptionUrls_\(profileId)", "lastSubscriptionSync_\(profileId)",
                    "pendingSubscriptionAdds_\(profileId)", "pendingSubscriptionRemovals_\(profileId)",
                    Self.fetchKey(profileId), Self.fetchKey("other-profile"), Self.fetchKey("global")] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private static func fetchKey(_ profileId: String) -> String { "pendingSubscriptionFetches_\(profileId)" }

    /// Wires a scripted delta client and runs one subscription sync, the step both delta orchestrators share.
    private func sync(_ client: ScriptedDeltaClient) async throws {
        manager.setSyncClient(client, deviceId: "test-device")
        _ = try await manager.syncSubscriptions()
    }

    private func isSubscribed(_ url: String) -> Bool {
        manager.subscriptions.contains { $0.url == url }
    }

    private func payload(_ url: String) -> NewPodcastPayload {
        NewPodcastPayload(url: url, parsed: ParsedPodcast(title: "Show \(url)"),
                          episodes: [ParsedEpisode(guid: "\(url)#1", title: "E1", audioUrl: "\(url)/1.mp3")],
                          sortOrder: 0)
    }

    /// Every podcast row the main context can read, after it picks up what the background context committed.
    private func storedUrls() throws -> Set<String> {
        context.refreshAllFromStore()
        return Set(try context.fetch(FetchDescriptor<Podcast>()).map(\.url))
    }

    // MARK: - The retry

    /// Both failure shapes `fetchFeed` has: a thrown error, and `nil` (a 304 or an unavailable feed).
    func test_retriesNewServerSubscription_whenFeedFetchFailedOnPreviousSync() async throws {
        let rows: [(name: String, failure: ScriptedFeedFetcher.Failure, url: String)] = [
            ("the fetch throws", .throwsError, "https://throws.example.com/feed.xml"),
            ("the fetch answers nil", .returnsNil, "https://nil.example.com/feed.xml"),
        ]
        for row in rows {
            feeds.fail([row.url], as: row.failure)
            let client = ScriptedDeltaClient(script: [
                SubscriptionDelta(add: [row.url], remove: [], timestamp: 1000),
                SubscriptionDelta(add: [], remove: [], timestamp: 2000),
            ])

            try await sync(client)

            XCTAssertFalse(isSubscribed(row.url), "[\(row.name)] precondition: the first fetch failed")
            XCTAssertEqual(manager.pendingSubscriptionFetches(), [row.url],
                           "[\(row.name)] a delta client never lists the show again, so this device remembers it")

            feeds.succeedEverywhere()
            let fetchesBefore = feeds.fetchCount(of: row.url)
            try await sync(client)

            XCTAssertTrue(isSubscribed(row.url), "[\(row.name)] the show arrives on the next sync, with no Force Pull")
            XCTAssertEqual(feeds.fetchCount(of: row.url) - fetchesBefore, 1, "[\(row.name)] fetched once, not twice")
            XCTAssertEqual(manager.pendingSubscriptionFetches(), [], "[\(row.name)] stored, so no longer pending")
            let sinces = await client.sinces
            XCTAssertEqual(sinces.last, 1000, "[\(row.name)] the cursor advanced after the failed sync: only the show is retried")
        }
    }

    /// `persistNewPodcasts` used to report a show inserted when `save()` was declined, so the sync called it stored.
    func test_aShowWhoseStoreSaveWasDeclined_isRetried_notReportedAsInserted() async throws {
        let client = ScriptedDeltaClient(script: [
            SubscriptionDelta(add: [showA], remove: [], timestamp: 1000),
            SubscriptionDelta(add: [], remove: [], timestamp: 2000),
        ])
        SuspensionGuard.shared = SuspensionGuard(acquire: { @Sendable _ in nil })   // no background time: saves are skipped

        try await sync(client)
        SuspensionGuard.shared = savedGuard

        XCTAssertEqual(try storedUrls(), [], "precondition: the declined save stored nothing")
        XCTAssertFalse(isSubscribed(showA))
        XCTAssertEqual(manager.pendingSubscriptionFetches(), [showA], "the show was not stored, so it is not forgotten")

        try await sync(client)

        XCTAssertTrue(isSubscribed(showA), "the next sync stores it")
        XCTAssertEqual(try storedUrls(), [showA])
        XCTAssertEqual(manager.pendingSubscriptionFetches(), [])
    }

    // MARK: - What drops a pending fetch

    private func assertAPendingFetchIsDropped(serverRemoves: Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let client = ScriptedDeltaClient(script: [
            SubscriptionDelta(add: [showA], remove: [], timestamp: 1000),
            SubscriptionDelta(add: [], remove: serverRemoves ? [showA] : [], timestamp: 2000),
        ])
        feeds.fail([showA])
        try await sync(client)
        XCTAssertEqual(manager.pendingSubscriptionFetches(), [showA], "precondition: the first fetch failed", file: file, line: line)

        feeds.succeedEverywhere()
        if !serverRemoves { manager.addPendingSubscriptionRemoval(showA) }
        let fetchesBefore = feeds.fetchCount(of: showA)
        try await sync(client)

        XCTAssertEqual(feeds.fetchCount(of: showA), fetchesBefore, "no fetch of a show that was removed", file: file, line: line)
        XCTAssertEqual(manager.pendingSubscriptionFetches(), [], "and it is no longer pending", file: file, line: line)
        XCTAssertFalse(isSubscribed(showA), file: file, line: line)
    }

    func test_aPendingFetch_isDropped_whenTheServerRemovesIt() async throws {
        try await assertAPendingFetchIsDropped(serverRemoves: true)
    }

    /// The user's own removal is a pending removal here; the show was never stored, so it is the removal that wins.
    func test_aPendingFetch_isDropped_whenTheUserRemovesIt() async throws {
        try await assertAPendingFetchIsDropped(serverRemoves: false)
    }

    /// Option (b) of the audit finding: the cursor advances, so a removal in the same delta runs once and only the
    /// show that failed is retried. Step 3 drops the validators of what it removes, which counts the runs.
    func test_aRetriedFetch_neverReplaysARemoval() async throws {
        let client = ScriptedDeltaClient(script: [
            SubscriptionDelta(add: [showA], remove: [showB], timestamp: 1000),
            SubscriptionDelta(add: [], remove: [], timestamp: 2000),
        ])
        feeds.fail([showA])
        try await sync(client)
        XCTAssertEqual(manager.pendingSubscriptionFetches(), [showA], "precondition: only the show that failed is pending")

        feeds.succeedEverywhere()
        try await sync(client)

        XCTAssertTrue(isSubscribed(showA), "the failed show is retried")
        XCTAssertEqual(feeds.invalidated.filter { $0 == showB }.count, 1, "B's removal ran in the first sync and never again")
        let sinces = await client.sinces
        XCTAssertEqual(sinces, [0, 1000])
    }

    /// A delta that lists a show the record already holds: the next delta re-lists a pending show whenever the sync that
    /// recorded it ended before the cursor moved (cancelled at the final gate), so the show is in `delta.add` and in the
    /// record at once. It is one candidate, fetched once, not once as an addition and once as a retry.
    func test_aDeltaThatRelistsAPendingShow_fetchesItOnce() async throws {
        let client = ScriptedDeltaClient(script: [
            SubscriptionDelta(add: [showA], remove: [], timestamp: 1000),
            SubscriptionDelta(add: [showA], remove: [], timestamp: 2000),
        ])
        feeds.fail([showA])
        try await sync(client)
        XCTAssertEqual(manager.pendingSubscriptionFetches(), [showA], "precondition: the first fetch failed")

        feeds.succeedEverywhere()
        let fetchesBefore = feeds.fetchCount(of: showA)
        try await sync(client)

        let sinces = await client.sinces
        XCTAssertEqual(sinces, [0, 1000], "precondition: the second pull is incremental, so the client is a delta client")
        XCTAssertEqual(feeds.fetchCount(of: showA) - fetchesBefore, 1, "listed and pending, the show is fetched once")
        context.refreshAllFromStore()
        XCTAssertEqual(try context.fetch(FetchDescriptor<Podcast>()).filter { $0.url == showA }.count, 1, "and stored once")
        XCTAssertEqual(manager.pendingSubscriptionFetches(), [])
    }

    /// A full list is authoritative: a pending show it still names is already in `delta.add`, and one it no longer
    /// names was removed elsewhere, with no `delta.remove` to say so. Retrying that one would fetch and store a show
    /// Step 5b then disassociates in the same sync. Two ways a pull is a full list: the client says so (Pro), or the
    /// cursor is 0 (a first sync, Force Pull, store recovery).
    func test_aFullList_neverRetriesAPendingShowItNoLongerLists() async throws {
        let rows: [(name: String, clientIsFullList: Bool, cursorIsZero: Bool, pending: String, listed: String)] = [
            ("a full-list client", true, false, "https://pending-full.example.com/feed.xml", "https://listed-full.example.com/feed.xml"),
            ("a delta client at cursor 0", false, true, "https://pending-zero.example.com/feed.xml", "https://listed-zero.example.com/feed.xml"),
        ]
        for row in rows {
            feeds.fail([row.pending])
            let first = ScriptedDeltaClient(script: [SubscriptionDelta(add: [row.pending], remove: [], timestamp: 1000)],
                                            returnsFullList: row.clientIsFullList)
            try await sync(first)
            XCTAssertEqual(manager.pendingSubscriptionFetches(), [row.pending], "[\(row.name)] precondition: the first fetch failed")

            // The show is gone from the server's list, and nothing in the delta says it was removed.
            feeds.succeedEverywhere()
            if row.cursorIsZero { UserDefaults.standard.removeObject(forKey: "lastSubscriptionSync_\(profileId)") }
            let fetchesBefore = feeds.fetchCount(of: row.pending)
            let second = ScriptedDeltaClient(script: [SubscriptionDelta(add: [row.listed], remove: [], timestamp: 2000)],
                                             returnsFullList: row.clientIsFullList)
            try await sync(second)

            XCTAssertEqual(feeds.fetchCount(of: row.pending), fetchesBefore, "[\(row.name)] a show the list no longer names is not fetched")
            XCTAssertFalse(try storedUrls().contains(row.pending), "[\(row.name)] and no row is stored for it")
            XCTAssertEqual(manager.pendingSubscriptionFetches(), [], "[\(row.name)] and it is no longer pending")
            XCTAssertTrue(isSubscribed(row.listed), "[\(row.name)] the list's own show arrives")
        }
    }

    // MARK: - Where the record lives

    func test_pendingFetches_areClearedWithTheProfile_andByStoreRecovery() throws {
        let defaults = UserDefaults.standard
        let keys = [Self.fetchKey(profileId), Self.fetchKey("other-profile"), Self.fetchKey("global")]
        for key in keys { defaults.set([showA], forKey: key) }

        manager.clearProfileData(profileId: "other-profile")

        XCTAssertNil(defaults.object(forKey: Self.fetchKey("other-profile")), "the profile's record goes with the profile")
        XCTAssertNotNil(defaults.object(forKey: Self.fetchKey(profileId)), "another profile's record stays")

        YourPodsApp.clearSyncStateForStoreRecovery()

        for key in keys {
            XCTAssertNil(defaults.object(forKey: key),
                         "\(key): the rebuilt store gets a full pull, so no record survives, and none is written back as an empty array")
        }
    }

    func test_pendingFetches_areKeptPerProfile() {
        UserDefaults.standard.set([showA], forKey: Self.fetchKey(profileId))
        UserDefaults.standard.set([showB], forKey: Self.fetchKey("other-profile"))

        XCTAssertEqual(manager.pendingSubscriptionFetches(), [showA], "the active profile's record")
    }

    // MARK: - SyncStore: a declined save is reported, and rolled back

    func test_persistNewPodcasts_returnsEmptyAndRollsBack_whenSaveDeclined() async throws {
        let store = SyncStore(container: container)
        SuspensionGuard.shared = SuspensionGuard(acquire: { @Sendable _ in nil })

        let inserted = await store.persistNewPodcasts([payload(showA)])
        SuspensionGuard.shared = savedGuard

        XCTAssertEqual(inserted, [], "nothing was stored, so nothing is reported inserted")
        // A rollback leaves the actor's context clean: the next save that succeeds must not commit the declined show.
        let next = await store.persistNewPodcasts([payload(showB)])
        XCTAssertEqual(next, [showB])
        XCTAssertEqual(try storedUrls(), [showB], "the declined show stayed out")
    }

    func test_deletePodcasts_reportsFalseAndRollsBack_whenSaveDeclined() async throws {
        context.insert(Podcast(url: showA, title: "A"))
        try context.save()
        let store = SyncStore(container: container)
        SuspensionGuard.shared = SuspensionGuard(acquire: { @Sendable _ in nil })

        let deleted = await store.deletePodcasts(urls: [showA])
        SuspensionGuard.shared = savedGuard

        XCTAssertFalse(deleted, "the delete was skipped")
        XCTAssertEqual(try storedUrls(), [showA], "the row is still there")
        // A rollback leaves the actor's context clean: the next save that succeeds must not commit the declined delete.
        let next = await store.persistNewPodcasts([payload(showB)])
        XCTAssertEqual(next, [showB])
        XCTAssertEqual(try storedUrls(), [showA, showB], "the declined delete stayed out")
    }

    /// The caller reads `true` as "reconcile the main context", so a delete that had nothing to do is not a failure.
    func test_deletePodcasts_reportsTrue_whenSavedOrWhenThereWasNothingToDelete() async throws {
        context.insert(Podcast(url: showA, title: "A"))
        try context.save()
        let store = SyncStore(container: container)

        let nothing = await store.deletePodcasts(urls: [])
        let absent = await store.deletePodcasts(urls: [showB])
        let saved = await store.deletePodcasts(urls: [showA])

        XCTAssertTrue(nothing)
        XCTAssertTrue(absent)
        XCTAssertTrue(saved)
        XCTAssertEqual(try storedUrls(), [])
    }
}

// MARK: - Test doubles

/// A delta client whose `pullSubscriptionChanges` answers one scripted delta per pull, then empty deltas at the
/// last timestamp. Timestamps in a script must be non-zero: a zero cursor reads as a first sync, a full list.
actor ScriptedDeltaClient: SyncClient {
    private var script: [SubscriptionDelta]
    let returnsFullSubscriptionList: Bool
    /// The `since` of every pull, in order.
    private(set) var sinces: [Int] = []

    init(script: [SubscriptionDelta], returnsFullList: Bool = false) {
        self.script = script
        self.returnsFullSubscriptionList = returnsFullList
    }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        sinces.append(since)
        guard !script.isEmpty else { return SubscriptionDelta(add: [], remove: [], timestamp: since) }
        return script.removeFirst()
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    var supportsQueueSync: Bool { false }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    var supportsSettingsSync: Bool { false }
}

/// A `FeedFetching` that fails for chosen URLs and records what it was asked, and when.
///
/// "When" is whether `subscriptionSyncProgress` was set: it is non-nil only inside the subscription step's fetch
/// loop, which tells that step's fetch of a show from the library refresh's fetch of the same show.
final class ScriptedFeedFetcher: FeedFetching, @unchecked Sendable {
    enum Failure: Sendable {
        case throwsError
        case returnsNil
    }

    struct Call: Equatable, Sendable {
        let url: String
        let duringSubscriptionStep: Bool
    }

    private let lock = NSLock()
    private var failures: [String: Failure] = [:]
    private var _calls: [Call] = []
    private var _invalidated: [String] = []
    private var probe: (@MainActor @Sendable () -> Bool)?

    func fail(_ urls: [String], as failure: Failure = .throwsError) {
        lock.withLock { for url in urls { failures[url] = failure } }
    }

    func succeedEverywhere() {
        lock.withLock { failures = [:] }
    }

    func setProbe(_ probe: @escaping @MainActor @Sendable () -> Bool) {
        lock.withLock { self.probe = probe }
    }

    var calls: [Call] { lock.withLock { _calls } }
    var invalidated: [String] { lock.withLock { _invalidated } }

    func fetchCount(of url: String) -> Int { calls.filter { $0.url == url }.count }

    func subscriptionStepFetchCount(of url: String) -> Int {
        calls.filter { $0.url == url && $0.duringSubscriptionStep }.count
    }

    func invalidateValidators(for urls: [String]) async {
        lock.withLock { _invalidated.append(contentsOf: urls) }
    }

    func fetchFeed(url feedUrl: String,
                   authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        let (failure, probe) = lock.withLock { (failures[feedUrl], self.probe) }
        let during: Bool = if let probe { await probe() } else { false }
        lock.withLock { _calls.append(Call(url: feedUrl, duringSubscriptionStep: during)) }
        switch failure {
        case .throwsError: throw URLError(.cannotConnectToHost)
        case .returnsNil: return nil
        case nil:
            return (ParsedPodcast(title: "Show \(feedUrl)"),
                    [ParsedEpisode(guid: "\(feedUrl)#1", title: "E1", audioUrl: "\(feedUrl)/1.mp3")])
        }
    }
}

extension PodcastManager {
    /// Tells `feeds` whether a fetch happens inside this manager's subscription step.
    func setProbeForSubscriptionStep(into feeds: ScriptedFeedFetcher) {
        feeds.setProbe { [weak self] in self?.subscriptionSyncProgress != nil }
    }
}

import XCTest
import SwiftData
@testable import YourPods

/// Settings labels "Force Push to Server" as pushing subscriptions AND episode actions, but step 2 was
/// `syncEpisodeActions(strategy: .deviceWins)`: flush the (usually empty) outbox, then pull. The local action map (the
/// positions and played flags) was never uploaded, so the only recovery tool the user has could not repair server state that
/// was never queued: the paused-era history, a Vault library promoted to a server (gap5-8).
///
/// The server's three conditions: every action keeps its ORIGINAL observation stamp (a send-time stamp would
/// rewind every device), each request body stays under the server's global 1 MiB limit, and the upload paces on Retry-After
/// (the global limit is 600 requests a minute per IP).
@MainActor
final class ForcePushActionMapTests: XCTestCase {

    private actor PushSpy: SyncClient {
        var supportsQueueSync: Bool { false }
        var supportsSettingsSync: Bool { false }
        private(set) var batches: [[EpisodeAction]] = []
        private var failures: [Error] = []
        /// When set, decides per upload attempt (1-based) whether it throws: a server that 429s every other request.
        private var failurePlan: (@Sendable (Int) -> Error?)?
        func setFailurePlan(_ plan: (@Sendable (Int) -> Error?)?) { failurePlan = plan }
        private(set) var attempts = 0
        private var acks: [ProPlaybackSyncResponse.Accepted]?
        /// What the server says it holds: episode URL to the event time of its row.
        private var serverTimes: [String: Int] = [:]
        private var listingFailures: [Error] = []
        private(set) var listings = 0
        /// Runs at the start of each upload attempt (1-based), before it is answered: lets a test change the app's state while
        /// a chunk is on its way.
        private var beforeUpload: (@Sendable (Int) async -> Void)?
        func setBeforeUpload(_ hook: (@Sendable (Int) async -> Void)?) { beforeUpload = hook }

        func setServerTimes(_ times: [String: Int]) { serverTimes = times }
        /// The next listings throw these, in order; after that they succeed.
        func failListing(_ errors: [Error]) { listingFailures = errors }

        func serverEpisodeEventTimes() async throws -> [String: Int] {
            listings += 1
            if !listingFailures.isEmpty { throw listingFailures.removeFirst() }
            return serverTimes
        }

        /// The next uploads throw these, in order; after that they succeed.
        func failNext(_ errors: [Error]) { failures = errors }
        func setAcks(_ list: [ProPlaybackSyncResponse.Accepted]?) { acks = list }

        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
            _ = try await uploadEpisodeActionsRecordingVersions(actions)
            return []
        }

        func uploadEpisodeActionsRecordingVersions(_ actions: [EpisodeAction]) async throws -> [ProPlaybackSyncResponse.Accepted]? {
            attempts += 1
            await beforeUpload?(attempts)
            if let error = failurePlan?(attempts) { throw error }
            if !failures.isEmpty { throw failures.removeFirst() }
            batches.append(actions)
            return acks
        }

        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: 0)
        }
        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
        func getQueue() async throws -> [QueueSyncItem] { [] }
    }

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let profileId = "force-push-profile"

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        UserDefaults.standard.removeObject(forKey: "episodeActionMap")
        manager = nil; context = nil; container = nil
        try await super.tearDown()
    }

    /// An observation time far in the past: whatever goes out, "now" is not it.
    private let observedBase = 1_700_000_000

    private func seed(_ count: Int, urlPadding: Int = 0, stamp: ((Int) -> Int)? = nil) {
        var map: [String: EpisodeAction] = [:]
        let pad = String(repeating: "x", count: urlPadding)
        for n in 1...count {
            let action = EpisodeAction(
                podcast: "https://example.com/feed-\(n % 7).xml\(pad)", episode: "https://example.com/ep-\(n).mp3\(pad)",
                guid: "g-\(n)", action: "play", timestamp: stamp?(n) ?? (observedBase + n), position: 100 + n, started: 0,
                total: 3600, device: "force-device")
            map["g-\(n)"] = action
        }
        manager.episodeActionSync.replaceActionMap(map)
    }

    // MARK: - The action map goes up

    func test_forcePush_uploadsTheWholeActionMap_withTheOriginalStamps() async {
        seed(3)
        let spy = PushSpy()
        manager.setSyncClient(spy, deviceId: "force-device")

        _ = await manager.forcePushToServer()

        let sent = await spy.batches.flatMap { $0 }
        XCTAssertEqual(sent.map(\.guid).compactMap { $0 }.sorted(), ["g-1", "g-2", "g-3"])
        XCTAssertEqual(Set(sent.map(\.timestamp)), Set((1...3).map { observedBase + $0 }),
                       "each action goes out with the time it was observed, never with the time of the push")
        XCTAssertEqual(sent.compactMap(\.position).sorted(), [101, 102, 103])
        let now = Int(Date().timeIntervalSince1970)
        XCTAssertTrue(sent.allSatisfy { $0.timestamp < now - 1_000 }, "nothing was restamped")
    }

    func test_forcePush_sendsFiftyToARequest() async {
        seed(120)
        let spy = PushSpy()
        manager.setSyncClient(spy, deviceId: "force-device")

        _ = await manager.forcePushToServer()

        let batches = await spy.batches
        XCTAssertEqual(batches.map(\.count), [50, 50, 20])
    }

    /// An action with no observation time cannot be sent honestly. A zero stamp would go out as "no event time", which
    /// the server reads as the gPodder-origin marker and auto-completes on.
    func test_forcePush_skipsAnActionWithNoObservationTime() async {
        seed(3, stamp: { $0 == 2 ? 0 : 1_700_000_000 + $0 })
        let spy = PushSpy()
        manager.setSyncClient(spy, deviceId: "force-device")

        _ = await manager.forcePushToServer()

        let sent = await spy.batches.flatMap { $0 }
        XCTAssertEqual(sent.compactMap(\.guid).sorted(), ["g-1", "g-3"])
    }

    /// NEGATIVE: Vault has no server; nothing goes anywhere and nothing is queued.
    func test_forcePush_withNoClient_doesNothing() async {
        seed(2)
        manager.setSyncClient(nil, deviceId: "local")

        let conflicts = await manager.forcePushToServer()

        XCTAssertTrue(conflicts.isEmpty)
        XCTAssertTrue(manager.episodeActionSync.outbox.isEmpty)
    }

    // MARK: - Chunks stay under the server's body limit

    func test_chunks_neverExceedTheCountOrTheEstimatedSize() {
        let huge = String(repeating: "x", count: 20_000)
        let actions = (1...100).map { n in
            EpisodeAction(podcast: "https://example.com/\(huge)", episode: "https://example.com/ep-\(n)/\(huge)", guid: "g-\(n)",
                          action: "play", timestamp: 1_700_000_000 + n, position: 1, started: 0, total: 2, device: "d")
        }
        let chunks = EpisodeActionSyncService.uploadChunks(actions)
        XCTAssertEqual(chunks.flatMap { $0 }.count, 100, "every action is in exactly one chunk")
        XCTAssertGreaterThan(chunks.count, 2, "20 KB URLs cannot be fifty to a request")
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.count, 50)
            XCTAssertLessThanOrEqual(EpisodeActionSyncService.estimatedUploadBytes(chunk), 512 * 1024)
        }
        XCTAssertEqual(EpisodeActionSyncService.uploadChunks([]).count, 0)
    }

    /// The real client's request body, for the worst chunk the library can build, under the server's global 1 MiB limit.
    func test_realClient_requestBodies_stayUnderOneMiB() async throws {
        let session = CapturingSession.make()
        let client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: ForcePushStubAuth(), session: session)
        let huge = String(repeating: "x", count: 6_000)
        var map: [String: EpisodeAction] = [:]
        for n in 1...200 {
            map["g-\(n)"] = EpisodeAction(
                podcast: "https://example.com/feed/\(huge)", episode: "https://example.com/ep-\(n)/\(huge)", guid: "g-\(n)-\(huge)",
                action: "play", timestamp: observedBase + n, position: 1, started: 0, total: 2, device: "d")
        }
        manager.episodeActionSync.replaceActionMap(map)
        CapturingSession.bodies = []

        let result = await manager.episodeActionSync.uploadActionMap(using: client, waitForRetryAfter: { _ in })

        XCTAssertEqual(result.sent, 200)
        XCTAssertGreaterThan(CapturingSession.bodies.count, 4, "6 KB strings cannot go fifty to a request")
        for body in CapturingSession.bodies {
            XCTAssertLessThan(body.count, 1_048_576, "the server rejects a request body over 1 MiB")
        }
    }

    // MARK: - Pacing

    /// A 429 is waited out (its Retry-After) and the same chunk goes again; the rest of the map follows.
    func test_aRateLimit_isWaitedOut_thenTheUploadContinues() async {
        seed(120)
        let spy = PushSpy()
        await spy.failNext([YourPodsProError.rateLimited(retryAfterSec: 7)])
        manager.setSyncClient(spy, deviceId: "force-device")
        var waits: [TimeInterval] = []

        let result = await manager.episodeActionSync.uploadActionMap(using: spy, waitForRetryAfter: { waits.append($0) })

        XCTAssertEqual(waits, [7], "waited for the server's Retry-After, once")
        XCTAssertEqual(result.sent, 120)
        let batches = await spy.batches
        XCTAssertEqual(batches.map(\.count), [50, 50, 20])
        XCTAssertNil(result.stoppedBy)
    }

    /// Not forever: three waits for one chunk, then the push stops and says why, so the button never spins for an hour.
    func test_repeatedRateLimits_endThePush() async {
        seed(120)
        let spy = PushSpy()
        await spy.failNext(Array(repeating: YourPodsProError.rateLimited(retryAfterSec: 60), count: 10))
        manager.setSyncClient(spy, deviceId: "force-device")
        var waits = 0

        let result = await manager.episodeActionSync.uploadActionMap(using: spy, waitForRetryAfter: { _ in waits += 1 })

        XCTAssertEqual(waits, 3)
        XCTAssertEqual(result.sent, 0)
        XCTAssertNotNil(result.stoppedBy)
    }

    func test_aRetryAfterThatIsAlreadyRunning_isWaitedOutBeforeTheFirstRequest() async {
        seed(2)
        let spy = PushSpy()
        manager.setSyncClient(spy, deviceId: "force-device")
        manager.syncBackoff.note(retryAfterSec: 30)
        var waits: [TimeInterval] = []

        let result = await manager.episodeActionSync.uploadActionMap(using: spy, waitForRetryAfter: { waits.append($0) })

        XCTAssertEqual(waits.count, 1)
        XCTAssertEqual(try XCTUnwrap(waits.first), 30, accuracy: 1)
        XCTAssertEqual(result.sent, 2)
        manager.syncBackoff.clear()
    }

    func test_aSystemicFailure_endsThePush_withoutSendingTheRest() async {
        seed(120)
        let spy = PushSpy()
        await spy.failNext([YourPodsProError.accountLocked])
        manager.setSyncClient(spy, deviceId: "force-device")

        let result = await manager.episodeActionSync.uploadActionMap(using: spy, waitForRetryAfter: { _ in })

        let attempts = await spy.attempts
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(result.sent, 0)
        XCTAssertNotNil(result.stoppedBy)
    }

    // MARK: - Only what the server does not already have (gap5-8b)

    private func epUrl(_ n: Int) -> String { "https://example.com/ep-\(n).mp3" }

    /// On the versionless arm a push strictly older than the row keeps its position by `GREATEST(stored, pushed)`: an older
    /// but larger position still moves the row forward. Re-sending an action that already landed, or
    /// one another device has moved past, adds nothing and can only do harm: another device rewound the episode or marked
    /// it unplayed (uncomplete leaves position 0 with a newer stamp), and this device's old end-of-episode action then lands
    /// by GREATEST. So Force Push lists what the server holds first and sends only an action whose stamp is newer than the
    /// server row's event time.
    func test_forcePush_doesNotResendAnActionTheServerAlreadyHas_orOneAnotherDeviceHasMovedPast() async {
        seed(3)
        let spy = PushSpy()
        await spy.setServerTimes([
            epUrl(1): observedBase + 1,      // this very action landed: same stamp
            epUrl(2): observedBase + 500,    // another device wrote after it (a rewind, or an unplay)
        ])                                   // episode 3: the server has no row
        manager.setSyncClient(spy, deviceId: "force-device")

        _ = await manager.forcePushToServer()

        let sent = await spy.batches.flatMap { $0 }
        XCTAssertEqual(sent.compactMap(\.guid), ["g-3"], "only the action the server has not acknowledged goes out")
    }

    func test_forcePush_sendsAnActionOnlyWhenItsStampIsStrictlyNewerThanTheServersRow() async {
        let cases: [(server: Int, sent: Bool)] = [(-1, true), (0, false), (1, false), (500, false)]
        for c in cases {
            seed(1)
            let spy = PushSpy()
            await spy.setServerTimes([epUrl(1): observedBase + 1 + c.server])
            manager.setSyncClient(spy, deviceId: "force-device")

            _ = await manager.forcePushToServer()

            let sent = await spy.batches.flatMap { $0 }
            XCTAssertEqual(!sent.isEmpty, c.sent, "server row \(c.server >= 0 ? "+" : "")\(c.server) s from the action")
        }
    }

    /// The case that motivated it: this device finished the episode earlier (position = duration), and the user has since
    /// marked it unplayed elsewhere. The server row has position 0 and a newer stamp.
    func test_forcePush_doesNotPutAnOldFinishBackOverAnUnplayDoneElsewhere() async {
        manager.episodeActionSync.replaceActionMap(["g-1": EpisodeAction(
            podcast: "https://example.com/feed.xml", episode: epUrl(1), guid: "g-1", action: "play",
            timestamp: observedBase, position: 3600, started: 0, total: 3600, device: "force-device")])
        let spy = PushSpy()
        await spy.setServerTimes([epUrl(1): observedBase + 3600])
        manager.setSyncClient(spy, deviceId: "force-device")

        let result = await manager.episodeActionSync.uploadActionMap(using: spy, waitForRetryAfter: { _ in })

        let attempts = await spy.attempts
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(result.sent, 0)
        XCTAssertEqual(result.skippedAlreadyOnServer, 1)
    }

    /// Not knowing what the server holds is not permission to send everything.
    func test_forcePush_whenTheServersRowsCannotBeRead_sendsNothing() async {
        seed(3)
        let spy = PushSpy()
        await spy.failListing([YourPodsProError.serverError(503)])
        manager.setSyncClient(spy, deviceId: "force-device")

        let result = await manager.episodeActionSync.uploadActionMap(using: spy, waitForRetryAfter: { _ in })

        let attempts = await spy.attempts
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(result.sent, 0)
        XCTAssertNotNil(result.stoppedBy)
    }

    func test_aRateLimitedListing_isWaitedOut_thenTheUploadGoesAhead() async {
        seed(2)
        let spy = PushSpy()
        await spy.failListing([YourPodsProError.rateLimited(retryAfterSec: 4)])
        var waits: [TimeInterval] = []

        let result = await manager.episodeActionSync.uploadActionMap(using: spy, waitForRetryAfter: { waits.append($0) })

        XCTAssertEqual(waits, [4])
        XCTAssertEqual(result.sent, 2)
    }

    /// An action Force Push has delivered is not left in the outbox to be sent again by the next flush.
    func test_deliveredActions_leaveTheOutbox() async {
        seed(2)
        let spy = PushSpy()
        manager.setSyncClient(spy, deviceId: "force-device")
        for action in manager.episodeActionSync.actionMap.values { manager.episodeActionSync.enqueueOutboxAction(action) }
        XCTAssertEqual(manager.episodeActionSync.outbox.count, 2, "precondition")

        _ = await manager.episodeActionSync.uploadActionMap(using: spy, waitForRetryAfter: { _ in })

        XCTAssertTrue(manager.episodeActionSync.outbox.isEmpty)
    }

    // MARK: - The real client lists the server's event times

    private final class ListingProtocol: URLProtocol {
        // Concurrency-safety: written by URLSession's loading thread while a request is in flight and read after it completes.
        nonisolated(unsafe) static var requests: [String] = []
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let url = request.url!
            Self.requests.append(url.path + (url.query.map { "?" + $0 } ?? ""))
            let body: String
            if url.query?.contains("since=TOKEN1") == true {
                body = #"{"states":[{"podcastUrl":"p","episodeUrl":"https://example.com/ep-2.mp3","positionSec":5,"clientUpdatedAt":null,"updatedAt":"2023-11-14T22:13:20Z"},{"podcastUrl":"p","episodeUrl":"https://example.com/ep-3.mp3","positionSec":5,"clientUpdatedAt":null,"updatedAt":null}],"timestamp":"TOKEN2","hasMore":false}"#
            } else {
                body = #"{"states":[{"podcastUrl":"p","episodeUrl":"https://example.com/ep-1.mp3","positionSec":5,"clientUpdatedAt":"2023-11-14T22:13:21.250Z","updatedAt":"2030-01-01T00:00:00Z"}],"timestamp":"TOKEN1","hasMore":true}"#
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    /// Through `any SyncClient`, so a drifted signature that stops witnessing the requirement fails here, not silently. The
    /// row's event time is `clientUpdatedAt` (never `updatedAt`, which the server bumps on every write), falling back to
    /// `updatedAt` only for a legacy row with none, and to "newer than anything" for a row with neither. Pages are followed.
    func test_realClient_listsEveryPage_byClientUpdatedAt() async throws {
        ListingProtocol.requests = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ListingProtocol.self]
        let client: any SyncClient = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: ForcePushStubAuth(),
                                                       session: URLSession(configuration: config))

        let times = try await client.serverEpisodeEventTimes()

        XCTAssertEqual(times["https://example.com/ep-1.mp3"], 1_700_000_001, "clientUpdatedAt, floored; the 2030 updatedAt is ignored")
        XCTAssertEqual(times["https://example.com/ep-2.mp3"], 1_700_000_000, "a legacy row with no event time falls back to updatedAt")
        XCTAssertEqual(times["https://example.com/ep-3.mp3"], Int.max, "a row with no time at all can't be outranked")
        XCTAssertEqual(ListingProtocol.requests.count, 2)
        XCTAssertEqual(ListingProtocol.requests.last, "/api/yourpods/playback/recent?since=TOKEN1", "the cursor goes back verbatim")
    }

    // MARK: - A listing that ends exactly at the page cap

    /// A server whose history fills exactly 40 pages: page `k` holds one row and answers `hasMore: true` with token `Tk`
    /// (the first page is the request with no `since`, page `k + 1` is `?since=Tk`), and the page after the cap, `?since=T40`,
    /// is whatever `pageAfterCap` says. That is the shape the real server produces (`hasMore` is `len(states) >= 500`, so a
    /// last page of exactly 500 rows still says `hasMore: true`; the sync contract, `Handler.GetRecentPlayback`).
    /// Any other token gets an empty page, so a client that over-reads shows up in `requests`.
    private final class CappedListingProtocol: URLProtocol {
        // Concurrency-safety: set by the test before its request starts; written/read by URLSession's loading thread while
        // a request is in flight and read after it completes (tests run one at a time here).
        nonisolated(unsafe) static var requests: [String] = []
        nonisolated(unsafe) static var pageAfterCap = ""
        static let pagesBeforeTheCap = 40
        static let eventTime = 1_700_000_000
        static let emptyPage = #"{"states":[],"timestamp":"TX","hasMore":false}"#

        static func episodeURL(_ page: Int) -> String { "https://example.com/ep-\(page).mp3" }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let url = request.url!
            Self.requests.append(url.path + (url.query.map { "?" + $0 } ?? ""))
            let since = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "since" }?.value
            let page: Int?
            if let since {
                page = since.hasPrefix("T") ? Int(since.dropFirst()).map { $0 + 1 } : nil
            } else {
                page = 1
            }
            let body: String
            if let page, page == Self.pagesBeforeTheCap + 1 {
                body = Self.pageAfterCap
            } else if let page, (1...Self.pagesBeforeTheCap).contains(page) {
                body = #"{"states":[{"podcastUrl":"p","episodeUrl":"\#(Self.episodeURL(page))","positionSec":5,"clientUpdatedAt":"2023-11-14T22:13:20Z","updatedAt":null}],"timestamp":"T\#(page)","hasMore":true}"#
            } else {
                body = Self.emptyPage
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func cappedListingClient(pageAfterCap: String) -> any SyncClient {
        CappedListingProtocol.requests = []
        CappedListingProtocol.pageAfterCap = pageAfterCap
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CappedListingProtocol.self]
        return YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: ForcePushStubAuth(),
                                 session: URLSession(configuration: config))
    }

    /// The server says `hasMore: true` on a full last page, so a listing of exactly 40 pages is only known to be complete
    /// by asking for the page after it, and finding it empty. Throwing at the cap instead would make Force Push refuse a
    /// library the app can list in full.
    func test_realClient_acceptsAListingThatEndsExactlyAtThePageCap() async throws {
        let client = cappedListingClient(pageAfterCap: #"{"states":[],"timestamp":"T41","hasMore":false}"#)

        let times = try await client.serverEpisodeEventTimes()

        XCTAssertEqual(times.count, CappedListingProtocol.pagesBeforeTheCap, "every row of every page, none dropped")
        for page in 1...CappedListingProtocol.pagesBeforeTheCap {
            XCTAssertEqual(times[CappedListingProtocol.episodeURL(page)], CappedListingProtocol.eventTime, "page \(page)")
        }
        XCTAssertEqual(CappedListingProtocol.requests.count, 41, "40 pages plus the one that proves the listing is complete")
        XCTAssertEqual(CappedListingProtocol.requests.last, "/api/yourpods/playback/recent?since=T40", "the cursor goes back verbatim")
    }

    /// The cap is still a cap: a page 41 that holds a row means the listing is longer than the app will read. A partial
    /// listing would let Force Push send over rows it never saw, so it throws, and it never asks for a 42nd page.
    func test_realClient_throws_whenThePageAfterTheCapStillHasRows() async throws {
        let client = cappedListingClient(pageAfterCap: #"{"states":[{"podcastUrl":"p","episodeUrl":"https://example.com/ep-41.mp3","positionSec":5,"clientUpdatedAt":"2023-11-14T22:13:20Z","updatedAt":null}],"timestamp":"T41","hasMore":true}"#)

        do {
            let times = try await client.serverEpisodeEventTimes()
            XCTFail("a listing with rows beyond page 41 must not be accepted (returned \(times.count) rows)")
        } catch {
            XCTAssertEqual(error as? YourPodsProError, .invalidResponse)
        }
        XCTAssertEqual(CappedListingProtocol.requests.count, 41, "exactly one page beyond the cap, never a 42nd")
        XCTAssertEqual(CappedListingProtocol.requests.last, "/api/yourpods/playback/recent?since=T40")
    }

    /// A page with no `states` key at all carries no rows: absent is empty here, as it is on every other page.
    func test_realClient_pageAfterTheCap_withNoStatesKey_isEmpty() async throws {
        let client = cappedListingClient(pageAfterCap: #"{"timestamp":"T41","hasMore":false}"#)

        let times = try await client.serverEpisodeEventTimes()

        XCTAssertEqual(times.count, CappedListingProtocol.pagesBeforeTheCap)
        XCTAssertEqual(CappedListingProtocol.requests.count, 41)
    }

    /// Everything page 41 can be, in one table. The rule is about rows, not about `hasMore`: a page 41 with any row is not
    /// accepted. A page 41 that carries rows and says `hasMore: false` is the real last page of a history a few rows past the
    /// cap, and merging it would give a complete listing; it is rejected all the same, deliberately: the listing exists so that
    /// Force Push sends nothing over a row it never saw, a refusal costs the person one more tap, and a wrong acceptance costs
    /// them listening positions. An empty page 41 is accepted whatever its `hasMore` says (the real server cannot send an empty
    /// page that says `true`).
    func test_realClient_pageAfterTheCap_isJudgedByItsRows_notByItsHasMore() async {
        let row = #"{"podcastUrl":"p","episodeUrl":"https://example.com/ep-41.mp3","positionSec":5,"clientUpdatedAt":"2023-11-14T22:13:20Z","updatedAt":null}"#
        let rows: [(name: String, page: String, accepted: Bool)] = [
            ("empty, hasMore false", #"{"states":[],"timestamp":"T41","hasMore":false}"#, true),
            ("empty, hasMore true", #"{"states":[],"timestamp":"T41","hasMore":true}"#, true),
            ("no states key, hasMore false", #"{"timestamp":"T41","hasMore":false}"#, true),
            ("one row, hasMore true", #"{"states":[\#(row)],"timestamp":"T41","hasMore":true}"#, false),
            ("one row, hasMore false: the real last page of a history just over the cap", #"{"states":[\#(row)],"timestamp":"T41","hasMore":false}"#, false),
        ]
        for row in rows {
            let client = cappedListingClient(pageAfterCap: row.page)
            do {
                let times = try await client.serverEpisodeEventTimes()
                XCTAssertTrue(row.accepted, "\(row.name): a listing with rows beyond page 41 must not be accepted (returned \(times.count) rows)")
                XCTAssertEqual(times.count, CappedListingProtocol.pagesBeforeTheCap, "\(row.name): the 40 pages' rows, and nothing from page 41")
            } catch {
                XCTAssertFalse(row.accepted, "\(row.name): should have been accepted, threw \(error)")
                XCTAssertEqual(error as? YourPodsProError, .invalidResponse, row.name)
            }
            XCTAssertEqual(CappedListingProtocol.requests.count, 41, "\(row.name): exactly one page beyond the cap, never a 42nd")
        }
    }

    // MARK: - The Retry-After budget is per chunk (rv-u2)

    /// A large map must not use up its waits early and then give up at the same place on every tap: three waits are
    /// allowed for each chunk, not for the whole push.
    func test_theRetryAfterBudget_isPerChunk_soALargeMapGetsThrough() async {
        seed(200)                                                  // four chunks of 50
        let spy = PushSpy()
        await spy.setFailurePlan { attempt in attempt % 2 == 1 ? YourPodsProError.rateLimited(retryAfterSec: 1) : nil }
        manager.setSyncClient(spy, deviceId: "force-device")
        var waits = 0

        let result = await manager.episodeActionSync.uploadActionMap(using: spy, waitForRetryAfter: { _ in waits += 1 })

        XCTAssertEqual(waits, 4, "each of the four chunks was answered 429 once and waited once")
        XCTAssertEqual(result.sent, 200)
        XCTAssertNil(result.stoppedBy)
    }

    // MARK: - gPodder profiles send only what the server lacks too (rv-u1)

    /// A gPodder / Nextcloud client has no `serverEpisodeEventTimes` of its own: the default lists the server's actions
    /// (every client's) and keeps each episode's newest timestamp. The actions this device pulled from other clients are
    /// the server's own, so they are never posted back; what this device recorded and the server lacks is.
    private actor GPodderStyleSpy: SyncClient {
        var supportsQueueSync: Bool { false }
        var supportsSettingsSync: Bool { false }
        private(set) var uploaded: [EpisodeAction] = []
        private(set) var listedSince: [Int] = []
        let serverActions: [EpisodeAction]
        init(serverActions: [EpisodeAction]) { self.serverActions = serverActions }
        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { uploaded.append(contentsOf: actions); return [] }
        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { listedSince.append(since); return serverActions }
        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: 0)
        }
        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
        func getQueue() async throws -> [QueueSyncItem] { [] }
    }

    func test_forcePush_onAGPodderProfile_leavesOutWhatTheServerAlreadyHolds_includingOtherClientsActions() async {
        seed(3)
        // Episode 1: pulled from another client (same stamp on the server). 2: the server holds a newer `new` from a third
        // client, which is not a `play`: it does not stand in for this device's play (rvb-12). 3: only this device has it.
        let server = [
            EpisodeAction(podcast: "p", episode: epUrl(1), guid: nil, action: "play", timestamp: observedBase + 1, position: 101,
                          started: 0, total: 3600, device: "antennapod"),
            EpisodeAction(podcast: "p", episode: epUrl(2), guid: nil, action: "new", timestamp: observedBase + 900, position: nil,
                          started: nil, total: nil, device: "kasts"),
        ]
        let spy = GPodderStyleSpy(serverActions: server)

        let result = await manager.episodeActionSync.uploadActionMap(using: spy, waitForRetryAfter: { _ in })

        let uploaded = await spy.uploaded
        XCTAssertEqual(uploaded.compactMap(\.guid).sorted(), ["g-2", "g-3"])
        XCTAssertEqual(result.skippedAlreadyOnServer, 1)
        let since = await spy.listedSince
        XCTAssertEqual(since, [0], "it lists the server's whole history once")
    }

    /// rvb-7: a 200 whose `accepted[]` omits an episode did not persist it, and the outbox flush
    /// retains such an entry. Force Push dropped every delivered action on any non-throwing return, losing the episode.
    func test_deliveredChunk_dropsOnlyTheEntriesTheServerAcknowledged() async {
        seed(2)
        let spy = PushSpy()
        await spy.setAcks([.init(episodeUrl: epUrl(1), version: 4)])        // the 200 omits episode 2
        manager.setSyncClient(spy, deviceId: "force-device")
        for action in manager.episodeActionSync.actionMap.values { manager.episodeActionSync.enqueueOutboxAction(action) }

        let result = await manager.episodeActionSync.uploadActionMap(using: spy, waitForRetryAfter: { _ in })

        XCTAssertEqual(result.sent, 1, "only what the server accepted is counted as sent")
        XCTAssertEqual(Set(manager.episodeActionSync.outbox.values.compactMap { $0.action.guid }), ["g-2"],
                       "the unacknowledged entry stays queued for the flush")
    }

    /// rvb-8: the candidates are computed once, up front. An undo that lands between two chunks (the Retry-After waits make
    /// that window long) replaces an episode's action in the map; the old end-of-episode play must not go out afterwards.
    func test_forcePush_anActionReplacedBetweenChunks_isNotSentFromTheOldSnapshot() async {
        seed(60)                                                   // chunks of 50 and 10
        let spy = PushSpy()
        let service: EpisodeActionSyncService = manager.episodeActionSync
        let observedBase = self.observedBase
        await spy.setBeforeUpload { attempt in
            guard attempt == 1 else { return }
            await MainActor.run {
                service.sendActionLocally(EpisodeAction(
                    podcast: "https://example.com/feed-6.xml", episode: "https://example.com/ep-55.mp3", guid: "g-55",
                    action: "play", timestamp: observedBase + 5_000, position: 0, started: 0, total: 3600, device: "force-device"))
            }
        }
        manager.setSyncClient(spy, deviceId: "force-device")

        _ = await service.uploadActionMap(using: spy, waitForRetryAfter: { _ in })

        let sent = await spy.batches.flatMap { $0 }
        XCTAssertFalse(sent.contains { $0.guid == "g-55" && $0.timestamp == observedBase + 55 },
                       "the superseded action of episode 55 went out after the replacement")
        XCTAssertEqual(sent.count, 59, "everything else still goes")
    }

    /// rvb-12: another client's `download`, `delete` or `new` for an episode is not a `play`: it must not stand in for this
    /// device's older play when the default listing decides what the server holds.
    func test_gPodderListing_countsOnlyPlayActions() async throws {
        let server = [
            EpisodeAction(podcast: "p", episode: epUrl(1), guid: nil, action: "play", timestamp: observedBase + 10, position: 5,
                          started: 0, total: 9, device: "antennapod"),
            EpisodeAction(podcast: "p", episode: epUrl(1), guid: nil, action: "download", timestamp: observedBase + 500, position: nil,
                          started: nil, total: nil, device: "kasts"),
            EpisodeAction(podcast: "p", episode: epUrl(2), guid: nil, action: "delete", timestamp: observedBase + 700, position: nil,
                          started: nil, total: nil, device: "kasts"),
        ]
        let spy = GPodderStyleSpy(serverActions: server)

        let times = try await spy.serverEpisodeEventTimes()

        XCTAssertEqual(times, [epUrl(1): observedBase + 10], "only the play counts; episode 2 has no play row at all")
    }

    /// A backgrounding cancel during the listing can surface as the client's translated `requestCancelled`; it is a
    /// cancel (no error banner), not a failure.
    func test_aTranslatedCancellationDuringTheListing_isACancel_notAFailure() async {
        seed(2)
        let spy = PushSpy()
        await spy.failListing([YourPodsProError.requestCancelled])

        let result = await manager.episodeActionSync.uploadActionMap(using: spy, waitForRetryAfter: { _ in })

        XCTAssertEqual(result.stoppedBy, "cancelled")
    }

    /// rvb-15: a replayed item must not claim now-playing. An hour-old `nowPlaying: true` would re-claim the server's
    /// now-playing row and other devices' players would adopt it (the 2026-10-06 stale re-claim class). The real client's
    /// body carries no `nowPlaying` (or `now_playing`) true for any replayed item.
    func test_realClient_replayedItems_neverClaimNowPlaying() async throws {
        let client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: ForcePushStubAuth(),
                                       session: CapturingSession.make())
        seed(3)
        CapturingSession.bodies = []

        let result = await manager.episodeActionSync.uploadActionMap(using: client, waitForRetryAfter: { _ in })

        XCTAssertEqual(result.sent, 3)
        let items = try CapturingSession.bodies.flatMap { body -> [[String: Any]] in
            try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [[String: Any]])
        }
        XCTAssertEqual(items.count, 3)
        for item in items {
            for key in ["nowPlaying", "now_playing"] {
                XCTAssertNotEqual(item[key] as? Bool, true, "a replayed item claimed now-playing (\(key))")
            }
        }
    }

    // MARK: - Versions

    func test_acks_advanceTheBaselines_likeTheOutboxFlush() async {
        seed(1)
        let store = PlaybackBaselineStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("force-push-baselines-\(UUID().uuidString).json"))
        store.recordAgreement(episodeUrl: "https://example.com/ep-1.mp3", version: 3, completed: false)
        manager.episodeActionSync.playbackBaselinesProvider = { store }
        let spy = PushSpy()
        await spy.setAcks([.init(episodeUrl: "https://example.com/ep-1.mp3", version: 9)])
        manager.setSyncClient(spy, deviceId: "force-device")

        _ = await manager.episodeActionSync.uploadActionMap(using: spy, waitForRetryAfter: { _ in })

        XCTAssertEqual(store.baseline(for: "https://example.com/ep-1.mp3")?.syncedVersion, 9,
                       "these writes bump each row's version: dropping the ack would make the next versioned push stale")
    }
}

private final class ForcePushStubAuth: AuthProvider, @unchecked Sendable {
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { "test@example.com" }
    func signIn(email: String, password: String) async throws -> String { "stub-token" }
    func createUser(email: String, password: String) async throws -> String { "stub-token" }
    func getValidToken() async throws -> String { "stub-token" }
    func signOut() async {}
}

/// Records the body of every request that reaches `/playback/sync` and answers 200.
private final class CapturingSession: URLProtocol {
    // Concurrency-safety: written by URLSession's loading thread while a request is in flight and read after it completes.
    nonisolated(unsafe) static var bodies: [Data] = []

    static func make() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CapturingSession.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read > 0 { data.append(buffer, count: read) }
            }
            stream.close()
        } else if let body = request.httpBody {
            data = body
        }
        if request.url?.path.hasSuffix("/playback/sync") == true { Self.bodies.append(data) }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        // Like the server: every item of the batch is accepted (an `accepted[]` that omitted one would mean it was not).
        let items = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        let accepted = items.compactMap { ($0["episode_url"] ?? $0["episodeUrl"]) as? String }
            .map { ["episodeUrl": $0, "version": 1] as [String: Any] }
        let answer: [String: Any] = ["message": "synced", "count": accepted.count, "accepted": accepted, "conflicts": [Any]()]
        client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: answer)) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

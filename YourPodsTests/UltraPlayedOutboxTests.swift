import XCTest
@testable import YourPods

/// The done-mark outbox: a moment or topic played to its end is posted at once, and a post that fails
/// stays in a per-account queue in `UserDefaults` that survives a relaunch and is replayed at the next YourPods sync.
///
/// Pure logic over an isolated defaults suite, a fake `UltraAPI` actor and injected `account`, `now` and `isEnabled`
/// closures: no network, no SwiftData, no sleeping. One case matters most here: a server without the topics build answers a
/// topic's mark `400 moment_required`, and that entry must be dropped, never retried on every sync.
@MainActor
final class UltraPlayedOutboxTests: XCTestCase {

    // MARK: Fixtures and harness

    private static let account = "listener@example.com"
    private static let otherAccount = "someone.else@example.com"
    private static let moment1 = "ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11"
    private static let moment2 = "ultra-moment:1b6d3f7a-2c4e-4a9b-9d0c-5e8f1a2b3c4d"
    private static let moment3 = "ultra-moment:c7a1e9d2-8f3b-4d6a-b5c0-7e2f9a4d1b6c"
    private static let topic1 = "ultra-topic:11111111-1111-4111-8111-111111111111"
    private static let start = Date(timeIntervalSince1970: 1_791_241_262)

    /// What the outbox sees of the world: who is signed in, what time it is, whether Ultra is on.
    @MainActor
    private final class World {
        var account: String? = UltraPlayedOutboxTests.account
        var now = UltraPlayedOutboxTests.start
        var enabled = true
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "UltraPlayedOutboxTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    private func makeOutbox(_ defaults: UserDefaults, _ world: World) -> UltraPlayedOutbox {
        UltraPlayedOutbox(defaults: defaults, account: { world.account }, now: { world.now },
                          isEnabled: { world.enabled })
    }

    /// A moment id that is unique per `n`, for the cap tests.
    private func momentId(_ n: Int) -> String { "ultra-moment:\(String(format: "%08d", n))-0000-4000-8000-000000000000" }

    /// Records `ids` one second apart, so each mark has its own `at`.
    private func record(_ ids: [String], into outbox: UltraPlayedOutbox, _ world: World) {
        for id in ids {
            outbox.record(clipId: id)
            world.now = world.now.addingTimeInterval(1)
        }
    }

    // MARK: - record

    func test_record_persistsAcrossANewInstance_inOrder_underTheAccountsKey() throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        record([Self.moment1, Self.topic1], into: outbox, world)

        let relaunched = makeOutbox(defaults, world)   // a new instance over the same defaults: the app was relaunched

        XCTAssertEqual(relaunched.pending.map(\.clipId), [Self.moment1, Self.topic1], "oldest first")
        XCTAssertEqual(relaunched.pending.map(\.at), [Self.start, Self.start.addingTimeInterval(1)],
                       "each mark keeps the time its end was reached, not the time it was sent")
        let stored = try XCTUnwrap(defaults.data(forKey: "ultraPlayedOutbox_\(Self.account)"),
                                   "the storage key is ultraPlayedOutbox_<account>")
        XCTAssertEqual(try JSONDecoder().decode([UltraPlayedMark].self, from: stored), relaunched.pending,
                       "the value is a JSON array of UltraPlayedMark")
    }

    func test_record_aSecondRecordOfTheSameClip_keepsTheEarliestAt_andItsPlace() throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        record([Self.moment1, Self.moment2], into: outbox, world)

        world.now = Self.start.addingTimeInterval(900)
        outbox.record(clipId: Self.moment1)

        XCTAssertEqual(outbox.pending, [UltraPlayedMark(clipId: Self.moment1, at: Self.start),
                                        UltraPlayedMark(clipId: Self.moment2, at: Self.start.addingTimeInterval(1))])
    }

    func test_pending_otherAccountsMarks_areInvisible_andKeptApart() throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        outbox.record(clipId: Self.moment1)

        world.account = Self.otherAccount
        XCTAssertEqual(outbox.pending, [], "another account sees none of the first account's marks")
        outbox.record(clipId: Self.moment2)
        XCTAssertEqual(outbox.pending.map(\.clipId), [Self.moment2])

        world.account = Self.account
        XCTAssertEqual(outbox.pending.map(\.clipId), [Self.moment1], "the first account's queue was not touched")
    }

    func test_record_withNoAccount_dropsTheMark_andWritesNothing() throws {
        let defaults = try makeDefaults()
        let world = World()
        world.account = nil
        let outbox = makeOutbox(defaults, world)

        outbox.record(clipId: Self.moment1)

        XCTAssertEqual(outbox.pending, [])
        XCTAssertTrue(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("ultraPlayedOutbox") }.isEmpty,
                      "no account: nothing is stored under any key")
        world.account = Self.account
        XCTAssertEqual(outbox.pending, [], "and signing in later does not bring it back")
    }

    func test_pending_aStoredValueThatIsNotAnArrayOfMarks_readsAsEmpty_andTheNextRecordWorks() throws {
        let defaults = try makeDefaults()
        let world = World()
        defaults.set(Data("not json".utf8), forKey: "ultraPlayedOutbox_\(Self.account)")
        let outbox = makeOutbox(defaults, world)

        XCTAssertEqual(outbox.pending, [])
        outbox.record(clipId: Self.moment1)

        XCTAssertEqual(outbox.pending.map(\.clipId), [Self.moment1])
    }

    func test_record_capsAtFiveHundred_droppingTheOldest() throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)

        record((0..<505).map(momentId), into: outbox, world)

        let ids = outbox.pending.map(\.clipId)
        XCTAssertEqual(ids.count, 500)
        XCTAssertEqual(ids.first, momentId(5), "the five oldest were dropped")
        XCTAssertEqual(ids.last, momentId(504), "the newest is kept")
    }

    func test_EDGE_record_atTheCap_aRepeatedClip_dropsNothing() throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        record((0..<500).map(momentId), into: outbox, world)

        outbox.record(clipId: momentId(3))

        XCTAssertEqual(outbox.pending.count, 500)
        XCTAssertEqual(outbox.pending.first?.clipId, momentId(0), "a repeat is not a new entry, so the oldest stays")
    }

    // MARK: - drain: what is posted

    func test_drain_postsEachMarkInOrderWithItsOwnTime_andDropsEachOnSuccess() async throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        record([Self.moment1, Self.topic1, Self.moment2], into: outbox, world)
        let api = FakeDoneMarkAPI()

        await outbox.drain(using: api)

        let posts = await api.posts
        XCTAssertEqual(posts.map(\.clipId), [Self.moment1, Self.topic1, Self.moment2])
        XCTAssertEqual(posts.map(\.at), [Self.start, Self.start.addingTimeInterval(1), Self.start.addingTimeInterval(2)])
        XCTAssertEqual(outbox.pending, [], "a 204 drops the entry")
    }

    func test_drain_aNilAPI_doesNothing() async throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        record([Self.moment1], into: outbox, world)

        await outbox.drain(using: nil)

        XCTAssertEqual(outbox.pending.map(\.clipId), [Self.moment1], "no profile client to post through: the mark waits")
    }

    func test_drain_aCancelledTask_postsNothing_andKeepsEveryMark() async throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        record([Self.moment1, Self.moment2], into: outbox, world)
        let api = FakeDoneMarkAPI()

        let task = Task {
            while !Task.isCancelled { await Task.yield() }   // runs the drain only once the cancel has landed
            await outbox.drain(using: api)
        }
        task.cancel()
        await task.value

        let posts = await api.posts
        XCTAssertEqual(posts, [], "a cancelled sync step posts nothing")
        XCTAssertEqual(outbox.pending.count, 2)
    }

    func test_drain_postsNothing_whileUltraIsOff_andWhenItIsBackPostsTheWaitingMarks() async throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        record([Self.moment1], into: outbox, world)
        let api = FakeDoneMarkAPI()

        world.enabled = false
        await outbox.drain(using: api)
        let whileOff = await api.posts
        XCTAssertEqual(whileOff, [], "nothing Ultra sends while the Ultra flag is off (the dark gate)")
        XCTAssertEqual(outbox.pending.map(\.clipId), [Self.moment1], "the mark waits for the flag")

        world.enabled = true
        await outbox.drain(using: api)
        let whenBack = await api.posts
        XCTAssertEqual(whenBack.map(\.clipId), [Self.moment1])
        XCTAssertEqual(outbox.pending, [])
    }

    // MARK: - drain: which failures drop an entry

    /// A refusal the server will give every time (or a Pro 402: Pro lapsed, so nothing lands). The entry is dropped and the
    /// drain goes on to the next one. The drop rule applies by status, whatever the body shape: every 4xx but 401, 408 and 429 (the
    /// session, a timeout, a limit) and the account-pending lock. In particular, a server without the topics build answers a
    /// topic's mark `400 moment_required`.
    private static func terminalFailures() -> [(name: String, error: any Error)] {[
        ("400 moment_required (a server without the topics build, or an id it cannot read)", UltraRefusal(status: 400, reason: "moment_required")),
        ("404 not found", UltraRefusal(status: 404, reason: "not_found")),
        ("422", UltraRefusal(status: 422, reason: "unprocessable")),
        ("a 403 with a reason word", UltraRefusal(status: 403, reason: "blocked")),
        ("a 409 with a reason word", UltraRefusal(status: 409, reason: "conflict")),
        ("a 400 with no reason word (ultraRequest throws .httpError)", YourPodsProError.httpError(400)),
        ("a 404 with no reason word", YourPodsProError.httpError(404)),
        ("a 410 with no reason word", YourPodsProError.httpError(410)),
        ("a 403 with no reason word (.forbidden)", YourPodsProError.forbidden),
        ("a 409 with no reason word (.conflict)", YourPodsProError.conflict),
        ("a 409 conflict_stale (.conflictStale)", YourPodsProError.conflictStale),
        ("the Pro 402", YourPodsProError.subscriptionRequired(nil)),
    ]}

    /// Failures that say nothing about the mark: the server is down, busy or unreachable, the session is not usable right now,
    /// or the account is locked for a while ("account pending", a 403 that passes). The Ultra 402 is account-level and the
    /// drain only runs while Ultra is on, so it keeps the entry too. The entry stays, the drain stops, and the entries behind
    /// it are not tried.
    private static func transientFailures() throws -> [(name: String, error: any Error)] {
        let anInfo = try JSONDecoder().decode(PaymentRequiredInfo.self, from: Data("{}".utf8))
        return [
            ("rate limited", YourPodsProError.rateLimited(retryAfterSec: 30)),
            ("a 503", YourPodsProError.serverError(503)),
            ("a 502 refusal with a reason word", UltraRefusal(status: 502, reason: "feed_unreachable")),
            ("a 401 refusal", UltraRefusal(status: 401, reason: "unauthorized")),
            ("a 408 refusal", UltraRefusal(status: 408, reason: "timeout")),
            ("a 429 refusal", UltraRefusal(status: 429, reason: "slow_down")),
            ("a 408 with no reason word", YourPodsProError.httpError(408)),
            ("unauthorized", YourPodsProError.unauthorized),
            ("account pending, the temporary lock (.accountLocked)", YourPodsProError.accountLocked),
            ("the Ultra 402", YourPodsProError.ultraRequired(anInfo)),
            ("no network, as the client translates it", YourPodsProError.connectionFailed(host: "api.yourpods.app", reason: "offline")),
            ("no network, as URLSession throws it", URLError(.notConnectedToInternet)),
            ("a timeout", URLError(.timedOut)),
            ("a cancelled request", YourPodsProError.requestCancelled),
            ("task cancellation", CancellationError()),
            ("an error nobody planned for", FakeDoneMarkAPI.Unplanned()),
        ]
    }

    func test_drain_aTerminalFailure_dropsThatEntry_andGoesOnToTheNext() async throws {
        for row in Self.terminalFailures() {
            let defaults = try makeDefaults()
            let world = World()
            let outbox = makeOutbox(defaults, world)
            record([Self.topic1, Self.moment2], into: outbox, world)
            let api = FakeDoneMarkAPI()
            await api.fail(Self.topic1, with: row.error)

            await outbox.drain(using: api)

            let posts = await api.posts
            XCTAssertEqual(posts.map(\.clipId), [Self.topic1, Self.moment2], "[\(row.name)] the next entry is still posted")
            XCTAssertEqual(outbox.pending, [], "[\(row.name)] the refused entry is dropped, never retried at every sync")
        }
    }

    func test_drain_aTransientFailure_keepsThatEntry_andStops() async throws {
        for row in try Self.transientFailures() {
            let defaults = try makeDefaults()
            let world = World()
            let outbox = makeOutbox(defaults, world)
            record([Self.moment1, Self.moment2, Self.moment3], into: outbox, world)
            let api = FakeDoneMarkAPI()
            await api.fail(Self.moment2, with: row.error)

            await outbox.drain(using: api)

            let posts = await api.posts
            XCTAssertEqual(posts.map(\.clipId), [Self.moment1, Self.moment2], "[\(row.name)] the entry behind the failure is not tried")
            XCTAssertEqual(outbox.pending.map(\.clipId), [Self.moment2, Self.moment3],
                           "[\(row.name)] the failed entry and the ones behind it stay, in order")
        }
    }

    /// The drop rule is total by status: for every status from 100 to 599, every error the client can throw for it is dropped when it is
    /// a 4xx other than 401, 408 and 429, and kept otherwise. The one exception is the account-pending lock (a 403 that passes).
    func test_isTerminal_isTotalByStatus() throws {
        let kept: Set<Int> = [401, 408, 429]
        for status in 100...599 {
            let expected = (400...499).contains(status) && !kept.contains(status)
            var errors: [(name: String, error: any Error)] = [
                ("UltraRefusal \(status)", UltraRefusal(status: status, reason: "x")),
                ("httpError(\(status))", YourPodsProError.httpError(status)),
            ]
            switch status {
            case 401: errors.append(("unauthorized", YourPodsProError.unauthorized))
            case 402: errors.append(("subscriptionRequired", YourPodsProError.subscriptionRequired(nil)))
            case 403: errors.append(("forbidden", YourPodsProError.forbidden))
            case 409: errors += [("conflict", YourPodsProError.conflict), ("conflictStale", YourPodsProError.conflictStale)]
            case 429: errors.append(("rateLimited", YourPodsProError.rateLimited(retryAfterSec: 10)))
            case 500...599: errors.append(("serverError(\(status))", YourPodsProError.serverError(status)))
            default: break
            }
            for (name, error) in errors {
                XCTAssertEqual(UltraPlayedOutbox.isTerminal(error), expected, "status \(status), \(name)")
            }
        }
        XCTAssertFalse(UltraPlayedOutbox.isTerminal(YourPodsProError.accountLocked), "account pending is the one 403 that passes")
        XCTAssertFalse(UltraPlayedOutbox.isTerminal(YourPodsProError.requestCancelled))
        XCTAssertFalse(UltraPlayedOutbox.isTerminal(URLError(.timedOut)))
    }

    func test_drain_afterATransientFailure_aLaterDrainRetriesFromTheFailedEntry() async throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        record([Self.moment1, Self.moment2], into: outbox, world)
        let api = FakeDoneMarkAPI()
        await api.fail(Self.moment1, with: URLError(.notConnectedToInternet))
        await outbox.drain(using: api)
        XCTAssertEqual(outbox.pending.count, 2, "precondition: nothing landed")

        await api.fail(Self.moment1, with: nil)   // the network is back
        await outbox.drain(using: api)

        let posts = await api.posts
        XCTAssertEqual(posts.map(\.clipId), [Self.moment1, Self.moment1, Self.moment2])
        XCTAssertEqual(outbox.pending, [])
    }

    // MARK: - drain: overlapping work

    func test_drain_aMarkRecordedWhileAPostIsInFlight_isPostedToo_neverLostToAWriteBack() async throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        record([Self.moment1, Self.moment2], into: outbox, world)
        let api = FakeDoneMarkAPI()
        let entered = expectation(description: "the first post is in flight")
        await api.hold(Self.moment1, entered: { entered.fulfill() })

        let drain = Task { await outbox.drain(using: api) }
        await fulfillment(of: [entered], timeout: 5)
        outbox.record(clipId: Self.moment3)   // the listener finishes another clip while the first post is out
        await api.release()
        await drain.value

        let posts = await api.posts
        XCTAssertEqual(posts.map(\.clipId), [Self.moment1, Self.moment2, Self.moment3])
        XCTAssertEqual(outbox.pending, [], "the late mark was kept and then posted")
    }

    func test_drain_whileAnotherDrainIsInFlight_returnsAtOnce_andPostsNothingTwice() async throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        record([Self.moment1], into: outbox, world)
        let api = FakeDoneMarkAPI()
        let entered = expectation(description: "the first post is in flight")
        await api.hold(Self.moment1, entered: { entered.fulfill() })
        let first = Task { await outbox.drain(using: api) }
        await fulfillment(of: [entered], timeout: 5)

        await outbox.drain(using: api)   // the sync's drain meets the post-at-once drain

        let whileHeld = await api.posts
        XCTAssertEqual(whileHeld.count, 1, "the second drain did not post the same mark again")
        await api.release()
        await first.value
        XCTAssertEqual(outbox.pending, [])
    }

    func test_drain_aSignOutMidFlight_postsNothingFurther_andDropsTheEntryFromTheAccountThatSentIt() async throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        record([Self.moment1, Self.moment2], into: outbox, world)
        let api = FakeDoneMarkAPI()
        let entered = expectation(description: "the first post is in flight")
        await api.hold(Self.moment1, entered: { entered.fulfill() })

        let drain = Task { await outbox.drain(using: api) }
        await fulfillment(of: [entered], timeout: 5)
        world.account = Self.otherAccount   // another profile becomes active while the post is out
        await api.release()
        await drain.value

        let posts = await api.posts
        XCTAssertEqual(posts.map(\.clipId), [Self.moment1], "the first account's next mark is not sent through the other account's client")
        world.account = Self.account
        XCTAssertEqual(outbox.pending.map(\.clipId), [Self.moment2], "the sent entry left the first account's queue, the rest waits")
        world.account = Self.otherAccount
        XCTAssertEqual(outbox.pending, [], "and nothing leaked into the other account")
    }

    // MARK: - The mark belongs to the account the clip was played under

    func test_activeAccount_isTheLiveOne() throws {
        let world = World()
        let outbox = makeOutbox(try makeDefaults(), world)
        XCTAssertEqual(outbox.activeAccount, Self.account)
        world.account = Self.otherAccount
        XCTAssertEqual(outbox.activeAccount, Self.otherAccount, "read at every use, so a profile switch re-points it")
        world.account = nil
        XCTAssertNil(outbox.activeAccount)
    }

    /// The account the clip was played under, not whoever is signed in by the time the mark is recorded.
    func test_record_withAnExplicitAccount_filesTheMarkUnderThatAccount_notTheLiveOne() throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)

        outbox.record(clipId: Self.moment1, account: Self.otherAccount)

        XCTAssertEqual(outbox.pending, [], "the live account has none of it")
        XCTAssertNil(defaults.data(forKey: "ultraPlayedOutbox_\(Self.account)"), "nothing under the live account's key")
        XCTAssertNotNil(defaults.data(forKey: "ultraPlayedOutbox_\(Self.otherAccount)"), "it is under the account that played it")
        world.account = Self.otherAccount
        XCTAssertEqual(outbox.pending.map(\.clipId), [Self.moment1], "and that account sees it when it is active again")
    }

    func test_record_withAnExplicitAccount_works_withNoAccountSignedIn() throws {
        let world = World()
        world.account = nil
        let outbox = makeOutbox(try makeDefaults(), world)

        outbox.record(clipId: Self.moment1, account: Self.account)

        world.account = Self.account
        XCTAssertEqual(outbox.pending.map(\.clipId), [Self.moment1], "the captured account is what keys the mark, not a live read")
    }

    /// A drain bound to an account posts only while that account is the active one: the client the caller holds belongs to it.
    func test_drain_boundToAnAccount_postsNothingWhileAnotherIsActive_andKeepsEveryMark() async throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        record([Self.moment1], into: outbox, world)
        let api = FakeDoneMarkAPI()

        await outbox.drain(using: api, boundTo: Self.otherAccount)
        let skipped = await api.posts
        XCTAssertEqual(skipped, [], "the client belongs to another account than the active one")
        XCTAssertEqual(outbox.pending.map(\.clipId), [Self.moment1], "the mark waits")

        await outbox.drain(using: api, boundTo: Self.account)
        let posted = await api.posts
        XCTAssertEqual(posted.map(\.clipId), [Self.moment1], "bound to the active account it posts")
        XCTAssertEqual(outbox.pending, [])
    }

    /// The mark of a clip played under account A, finished after the listener switched to B: it is kept under A and is not
    /// posted through B's client, and B's own marks are not sent through the call either.
    func test_recordAndSend_forAnAccountThatIsNoLongerActive_keepsTheMarkForIt_andPostsNothing() async throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        let api = FakeDoneMarkAPI()

        await outbox.recordAndSend(clipId: Self.moment1, account: Self.otherAccount, using: api).value

        let posts = await api.posts
        XCTAssertEqual(posts, [], "never through the other account's client")
        XCTAssertEqual(outbox.pending, [], "the active account's queue is untouched")
        world.account = Self.otherAccount
        XCTAssertEqual(outbox.pending.map(\.clipId), [Self.moment1], "the mark waits under the account that played it")
    }

    // MARK: - recordAndSend (called once from onFinished)

    func test_recordAndSend_recordsThenPostsOnce_andDropsTheEntry() async throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        let api = FakeDoneMarkAPI()

        await outbox.recordAndSend(clipId: Self.topic1, account: Self.account, using: api).value

        let posts = await api.posts
        XCTAssertEqual(posts, [FakeDoneMarkAPI.Post(clipId: Self.topic1, at: Self.start)])
        XCTAssertEqual(outbox.pending, [])
    }

    func test_recordAndSend_aFailedPost_leavesTheMarkQueued() async throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        let api = FakeDoneMarkAPI()
        await api.fail(Self.moment1, with: URLError(.notConnectedToInternet))

        await outbox.recordAndSend(clipId: Self.moment1, account: Self.account, using: api).value

        XCTAssertEqual(outbox.pending, [UltraPlayedMark(clipId: Self.moment1, at: Self.start)],
                       "recorded before it was sent, so a failed or killed post loses nothing")
    }

    func test_recordAndSend_withNoClient_stillRecordsTheMark() async throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)

        await outbox.recordAndSend(clipId: Self.moment1, account: Self.account, using: nil).value

        XCTAssertEqual(outbox.pending.map(\.clipId), [Self.moment1], "a Vault or gPodder profile has no client: the mark waits for YourPods sync")
    }
}

// MARK: - The fake API

/// An `UltraAPI` that records `clipPlayed` and can fail or hold one clip. Every other method is unused here and throws.
private actor FakeDoneMarkAPI: UltraAPI {
    struct Unplanned: Error {}
    struct Post: Equatable, Sendable { let clipId: String; let at: Date }

    private(set) var posts: [Post] = []
    /// More posts than this in one test means the drain is looping. The fake fails the test and then succeeds, so the drain
    /// ends and the run is not wedged.
    private let postLimit = 40
    private var failures: [String: any Error] = [:]
    private var heldClip: String?
    private var enteredHandler: (@Sendable () -> Void)?
    private var gate: CheckedContinuation<Void, Never>?

    /// From now on a post of `clipId` throws `error` (nil: succeeds again).
    func fail(_ clipId: String, with error: (any Error)?) { failures[clipId] = error }

    /// The next post of `clipId` (only that one) records itself, calls `entered` and parks until `release()`. A second post
    /// of the same clip is not held, so a drain that wrongly posts it twice fails an assertion instead of crashing the run.
    func hold(_ clipId: String, entered: @escaping @Sendable () -> Void) {
        heldClip = clipId
        enteredHandler = entered
    }

    func release() {
        heldClip = nil
        gate?.resume()
        gate = nil
    }

    func clipPlayed(clipId: String, at: Date) async throws {
        posts.append(Post(clipId: clipId, at: at))
        if posts.count > postLimit {
            XCTFail("more than \(postLimit) posts: the drain is looping on \(clipId)")
            return
        }
        if heldClip == clipId {
            heldClip = nil
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                gate = continuation
                enteredHandler?()
            }
        }
        if let error = failures[clipId] { throw error }
    }

    func unlock(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer { throw Unplanned() }
    func feedEpisodes(feedUrl: String) async throws -> UltraFeedEpisodes { throw Unplanned() }
    func episode(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer? { throw Unplanned() }
    func requests(limit: Int) async throws -> UltraRequestsAnswer { throw Unplanned() }
    func credits() async throws -> UltraCredits { throw Unplanned() }
    func follows() async throws -> [UltraFollow] { throw Unplanned() }
    func follow(feedUrl: String) async throws -> UltraFollow { throw Unplanned() }
    func unfollow(feedUrl: String) async throws -> Bool { throw Unplanned() }
    func showcase() async throws -> [UltraShowcaseFeed] { throw Unplanned() }
}

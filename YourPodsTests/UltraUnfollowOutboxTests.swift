import XCTest
import os
@testable import YourPods

/// The unfollow outbox. In Ultra-only mode the library lives elsewhere, so the
/// server never learns that a followed podcast left it: the app records the removal here and ends the follow at the next drain.
///
/// An unfollow is sent only for a feed the server's own follows list already names (rule 3), so no library address leaves the device
/// that the account had not already sent. Pure logic over an isolated defaults suite and a fake `UltraAPI`: no network, no sleeping.
@MainActor
final class UltraUnfollowOutboxTests: XCTestCase {

    // MARK: Fixtures and harness

    private static let account = "listener@example.com"
    private static let otherAccount = "someone.else@example.com"

    /// What the outbox sees of the world: who is signed in, what time it is, whether Ultra is on.
    @MainActor
    private final class World {
        var account: String? = UltraUnfollowOutboxTests.account
        var now = Date(timeIntervalSince1970: 0)
        var enabled = true
    }

    /// The vendored `ultra-follows-response`: `followed` is its first entry, created at `t0`.
    private struct Follows {
        let followed: UltraFollow
        var t0: Date { followed.createdAt ?? .distantPast }
        var key: String { UltraFeedKey.key(followed.feedUrl) ?? "" }
        /// The same follow, created at `date`.
        func createdAt(_ date: Date?) -> UltraFollow { UltraFollow(feedUrl: followed.feedUrl, createdAt: date, pausedSince: nil) }
    }

    private func follows() throws -> Follows {
        let answer = try JSONDecoder().decode(UltraFollowsAnswer.self, from: UltraFixtures.data("ultra-follows-response"))
        let first = try XCTUnwrap(answer.follows.first, "the fixture lists a follow")
        XCTAssertNotNil(first.createdAt, "precondition: the fixture's follow has a createdAt")
        return Follows(followed: first)
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "UltraUnfollowOutboxTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    private func makeOutbox(_ defaults: UserDefaults, _ world: World) -> UltraUnfollowOutbox {
        UltraUnfollowOutbox(defaults: defaults, account: { world.account }, now: { world.now }, isEnabled: { world.enabled })
    }

    // MARK: - record

    /// (what is recorded, under which account) → what is pending, as `UltraPlayedOutboxTests`' record rows.
    func test_record_keysByFeedKey_keepsTheFirstTime_capsAt500_andDropsWithNoAccountOrNoKey() throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        let t0 = world.now
        let show = "https://feeds.example.com/show.xml"

        // Keyed by feed key, stored under the account's key, oldest first.
        outbox.record(feedUrl: show)
        world.now = t0.addingTimeInterval(60)
        outbox.record(feedUrl: "https://feeds.example.com/other.xml")
        XCTAssertEqual(outbox.pending, [
            UltraPendingUnfollow(feedKey: "feeds.example.com/show.xml", feedUrl: show, removedAt: t0),
            UltraPendingUnfollow(feedKey: "feeds.example.com/other.xml", feedUrl: "https://feeds.example.com/other.xml",
                                 removedAt: t0.addingTimeInterval(60)),
        ])
        let stored = try XCTUnwrap(defaults.data(forKey: "ultraUnfollowOutbox_\(Self.account)"), "stored under ultraUnfollowOutbox_<account>")
        XCTAssertEqual(try JSONDecoder().decode([UltraPendingUnfollow].self, from: stored), outbox.pending)
        XCTAssertEqual(makeOutbox(defaults, world).pending.count, 2, "a relaunch reads the same entries")

        // Another spelling of the same feed is the same entry, and the first time stays.
        world.now = t0.addingTimeInterval(900)
        outbox.record(feedUrl: "HTTPS://Feeds.Example.com/show.xml/")
        XCTAssertEqual(outbox.pending.count, 2, "one entry per feed key")
        XCTAssertEqual(outbox.pending.first?.removedAt, t0, "the first removal time is kept")
        XCTAssertEqual(outbox.pending.first?.feedUrl, show, "and its address")

        // An explicit account files the entry there, whatever the active one is.
        outbox.record(feedUrl: "https://elsewhere.example.com/feed", account: Self.otherAccount)
        XCTAssertEqual(outbox.pending.count, 2, "the active account's queue is untouched")
        world.account = Self.otherAccount
        XCTAssertEqual(outbox.pending.map(\.feedKey), ["elsewhere.example.com/feed"])
        world.account = Self.account

        // No key (not an Ultra feed): dropped.
        outbox.record(feedUrl: "ftp://feeds.example.com/show.xml")
        XCTAssertEqual(outbox.pending.count, 2, "an address with no feed key is dropped")

        // No account: dropped, nothing written.
        let empty = try makeDefaults()
        let noAccount = World()
        noAccount.account = nil
        makeOutbox(empty, noAccount).record(feedUrl: show)
        XCTAssertTrue(empty.dictionaryRepresentation().keys.filter { $0.hasPrefix("ultraUnfollowOutbox") }.isEmpty,
                      "no account: nothing is stored under any key")

        // The cap: 500 kept, the oldest first to go.
        let capped = makeOutbox(try makeDefaults(), world)
        for n in 0..<(UltraUnfollowOutbox.cap + 3) { capped.record(feedUrl: "https://cap.example.com/\(n)") }
        XCTAssertEqual(UltraUnfollowOutbox.cap, 500)
        XCTAssertEqual(capped.pending.count, 500)
        XCTAssertEqual(capped.pending.first?.feedKey, "cap.example.com/3", "the three oldest went")

        // dropAll empties one account's queue and no other.
        outbox.dropAll(account: Self.account)
        XCTAssertEqual(outbox.pending, [])
        world.account = Self.otherAccount
        XCTAssertEqual(outbox.pending.count, 1, "another account's entries stay")
    }

    // MARK: - Expiry

    private static let day: TimeInterval = 24 * 60 * 60

    /// The stored list for `account`, read straight from `defaults`: what a relaunch would find, whatever the outbox holds in memory.
    private func stored(_ defaults: UserDefaults, _ account: String = UltraUnfollowOutboxTests.account) throws -> [UltraPendingUnfollow] {
        guard let data = defaults.data(forKey: "ultraUnfollowOutbox_\(account)") else { return [] }
        return try JSONDecoder().decode([UltraPendingUnfollow].self, from: data)
    }

    /// An outbox holding one entry for `feedUrl`, recorded at `recordedAt`, with the clock then moved on by `age` (negative: back).
    /// Nothing reads the list after the move, so the test chooses which path loads it first.
    private func makeOutbox(holdingAnEntry feedUrl: String, aged age: TimeInterval, recordedAt: Date,
                            _ defaults: UserDefaults, _ world: World) -> UltraUnfollowOutbox {
        let outbox = makeOutbox(defaults, world)
        world.now = recordedAt
        outbox.record(feedUrl: feedUrl)
        world.now = recordedAt.addingTimeInterval(age)
        return outbox
    }

    /// Clock at T; record A; clock at T + 31 days; record B. A is dropped unsent, B stays, and a drain ends only B's follow. Both
    /// follows pre-date their removals, so rule 3 of `drain` would send A were it still owed.
    func test_anEntryOlderThanThirtyDays_isDroppedUnsent_andAYoungerOneStays() async throws {
        let f = try follows()
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        let a = f.followed.feedUrl
        let b = "https://feeds.example.com/other.xml"
        let followOfB = UltraFollow(feedUrl: b, createdAt: f.t0, pausedSince: nil)
        let t = f.t0.addingTimeInterval(3600)

        world.now = t
        outbox.record(feedUrl: a)
        world.now = t.addingTimeInterval(31 * Self.day)
        outbox.record(feedUrl: b)

        XCTAssertEqual(outbox.pending.map(\.feedUrl), [b])
        let api = FakeUnfollowAPI()
        await outbox.drain(using: api, boundTo: Self.account, follows: [f.followed, followOfB], libraryKeys: [])
        let calls = await api.unfollows
        XCTAssertEqual(calls, [b], "A expired and is never sent; B is")
        XCTAssertEqual(outbox.pending, [])
    }

    /// The limit is 30 days, and an entry that old, to the second, is not yet expired.
    func test_EDGE_anEntryExactlyThirtyDaysOld_stays() async throws {
        let f = try follows()
        XCTAssertEqual(UltraUnfollowOutbox.maxAge, 30 * Self.day, "30 days")
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(holdingAnEntry: f.followed.feedUrl, aged: UltraUnfollowOutbox.maxAge,
                                recordedAt: f.t0.addingTimeInterval(3600), defaults, world)

        XCTAssertEqual(outbox.pending.count, 1)
        XCTAssertEqual(try stored(defaults).count, 1, "and still stored")
        let api = FakeUnfollowAPI()
        await outbox.drain(using: api, boundTo: Self.account, follows: [f.followed], libraryKeys: [])
        let calls = await api.unfollows
        XCTAssertEqual(calls, [f.followed.feedUrl], "it is still sent")
    }

    /// (age of the entry when the list is loaded) → whether it stays. A clock that ran backwards makes the age negative.
    func test_EDGE_expiryBoundary_table() throws {
        let rows: [(name: String, age: TimeInterval, stays: Bool)] = [
            ("a second short of the limit", UltraUnfollowOutbox.maxAge - 1, true),
            ("a second past the limit", UltraUnfollowOutbox.maxAge + 1, false),
            ("the clock ran backwards: removed after now", -3600, true),
        ]
        for row in rows {
            let defaults = try makeDefaults()
            let outbox = makeOutbox(holdingAnEntry: "https://feeds.example.com/show.xml", aged: row.age,
                                    recordedAt: Date(timeIntervalSince1970: 1_000_000_000), defaults, World())
            XCTAssertEqual(outbox.pending.count, row.stays ? 1 : 0, row.name)
            XCTAssertEqual(try stored(defaults).count, row.stays ? 1 : 0, "\(row.name): stored")
        }
    }

    /// Every path that loads the list drops an expired entry, and writes the drop back, so it is neither sent nor read again. Each
    /// row loads the list first by the path under test, with nothing reading `pending` before it.
    func test_everyPathThatLoadsTheList_dropsAnExpiredEntry_andWritesTheDropBack() async throws {
        enum Path: String, CaseIterable { case pending, record, drain }
        let f = try follows()
        let fresh = "https://feeds.example.com/fresh.xml"
        for path in Path.allCases {
            let defaults = try makeDefaults()
            let world = World()
            let outbox = makeOutbox(holdingAnEntry: f.followed.feedUrl, aged: UltraUnfollowOutbox.maxAge + 1,
                                    recordedAt: f.t0.addingTimeInterval(3600), defaults, world)
            let api = FakeUnfollowAPI()

            switch path {
            case .pending: _ = outbox.pending
            case .record: outbox.record(feedUrl: fresh)
            case .drain: await outbox.drain(using: api, boundTo: Self.account, follows: [f.followed], libraryKeys: [])
            }

            let calls = await api.unfollows
            XCTAssertEqual(calls, [], "\(path): the expired entry is not sent")
            XCTAssertEqual(try stored(defaults).map(\.feedUrl), path == .record ? [fresh] : [], "\(path): the drop is stored")
        }
    }

    /// `retire` keeps a removed account's owed unfollows (`UltraDeviceState`). They sit untouched while another account is active,
    /// and expire the first time their own account loads them.
    func test_anEntryKeptForAnotherAccount_expiresWhenThatAccountIsActiveAgain() throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        outbox.record(feedUrl: "https://feeds.example.com/show.xml", account: Self.otherAccount)
        world.now = world.now.addingTimeInterval(UltraUnfollowOutbox.maxAge + 1)

        XCTAssertEqual(outbox.pending, [], "the active account has none")
        XCTAssertEqual(try stored(defaults, Self.otherAccount).count, 1, "the other account's list is not loaded, so it is untouched")
        world.account = Self.otherAccount
        XCTAssertEqual(outbox.pending, [], "expired once its own account loads it")
        XCTAssertEqual(try stored(defaults, Self.otherAccount), [], "and the drop is stored")
    }

    // MARK: - The sweep (closing the at-rest residue)

    /// Every account's stored list is pruned, not only the active one's: a list for an account that never comes back is never
    /// loaded, so only the sweep reaches it. A list the sweep empties loses its key; one that keeps an entry keeps its key, with
    /// the younger entries as they were; a list with nothing expired is left alone.
    func test_sweepExpired_prunesEveryAccountsList_removesAnEmptiedKey_andKeepsTheRest() throws {
        let defaults = try makeDefaults()
        let world = World()
        let outbox = makeOutbox(defaults, world)
        let t = Date(timeIntervalSince1970: 1_000_000_000)
        let third = "third@example.com"
        let old = "https://feeds.example.com/old.xml"
        let young = "https://feeds.example.com/young.xml"
        let mine = "https://feeds.example.com/mine.xml"

        world.now = t
        outbox.record(feedUrl: old, account: Self.otherAccount)
        outbox.record(feedUrl: old, account: third)
        world.now = t.addingTimeInterval(20 * Self.day)
        outbox.record(feedUrl: young, account: Self.otherAccount)
        outbox.record(feedUrl: mine)
        let unrelated = "ultraPlayedOutbox_\(Self.otherAccount)"
        defaults.set(Data([1, 2, 3]), forKey: unrelated)
        world.now = t.addingTimeInterval(31 * Self.day)
        let activeBefore = try stored(defaults)

        outbox.sweepExpired()

        XCTAssertEqual(try stored(defaults, Self.otherAccount).map(\.feedUrl), [young], "the second account keeps its unexpired entry")
        XCTAssertNil(defaults.object(forKey: "ultraUnfollowOutbox_\(third)"), "an emptied list loses its key")
        XCTAssertEqual(try stored(defaults), activeBefore, "the active account's unexpired list is as it was")
        XCTAssertEqual(defaults.data(forKey: unrelated), Data([1, 2, 3]), "a key that only looks alike is not touched")
    }

    /// Nothing to drop means nothing written, whether there is no key at all or only young lists; an expired list costs one write.
    func test_sweepExpired_writesNothing_unlessSomethingExpired() throws {
        let name = "UltraUnfollowOutboxTests.sweep.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let defaults = try XCTUnwrap(UltraRecordingDefaults(suiteName: name))
        let world = World()
        let outbox = makeOutbox(defaults, world)

        outbox.sweepExpired()
        XCTAssertEqual(defaults.writes, [], "no key present: nothing written")

        outbox.record(feedUrl: "https://feeds.example.com/show.xml")
        outbox.record(feedUrl: "https://feeds.example.com/other.xml", account: Self.otherAccount)
        defaults.resetWrites()
        world.now = world.now.addingTimeInterval(UltraUnfollowOutbox.maxAge)
        outbox.sweepExpired()
        XCTAssertEqual(defaults.writes, [], "only lists that are not yet expired: nothing written")

        world.now = world.now.addingTimeInterval(1)
        outbox.sweepExpired()
        XCTAssertEqual(defaults.writes.sorted(), ["remove ultraUnfollowOutbox_\(Self.account)", "remove ultraUnfollowOutbox_\(Self.otherAccount)"],
                       "each expired list is removed once, and nothing else is written")
    }

    // MARK: - drain

    /// (entry removedAt, follows, libraryKeys) → (unfollow calls, pending after).
    func test_drain_table() async throws {
        let f = try follows()
        let hour: TimeInterval = 3600
        let rows: [(name: String, removedAt: Date, follows: [UltraFollow]?, library: Set<String>, calls: [String], pending: Int)] = [
            ("followed, removed here: ended", f.t0.addingTimeInterval(hour), [f.followed], [], [f.followed.feedUrl], 0),
            ("Review Focus 1: not known yet, kept", f.t0.addingTimeInterval(hour), nil, [], [], 1),
            ("never followed: nothing sent", f.t0.addingTimeInterval(hour), [], [], [], 0),
            ("Review Focus 5: followed again since", f.t0.addingTimeInterval(hour), [f.createdAt(f.t0.addingTimeInterval(2 * hour))], [], [], 0),
            ("Review Focus 5: subscribed again", f.t0.addingTimeInterval(hour), [f.followed], [f.key], [], 0),
            ("EDGE: a follow with no createdAt is ended", f.t0.addingTimeInterval(hour), [f.createdAt(nil)], [], [f.followed.feedUrl], 0),
            ("EDGE: followed at the very moment it was removed is ended", f.t0, [f.followed], [], [f.followed.feedUrl], 0),
        ]
        for row in rows {
            let world = World()
            world.now = row.removedAt
            let outbox = makeOutbox(try makeDefaults(), world)
            outbox.record(feedUrl: f.followed.feedUrl)
            let api = FakeUnfollowAPI()

            await outbox.drain(using: api, boundTo: Self.account, follows: row.follows, libraryKeys: row.library)

            let calls = await api.unfollows
            XCTAssertEqual(calls, row.calls, row.name)
            XCTAssertEqual(outbox.pending.count, row.pending, row.name)
        }
    }

    func test_drain_removedFalse_isSuccess_andATransportErrorKeepsTheEntry() async throws {
        let f = try follows()
        let rows: [(name: String, answer: FakeUnfollowAPI.Answer, pending: Int)] = [
            ("removed: true", .removed(true), 0),
            ("removed: false is success", .removed(false), 0),
            ("a timeout keeps the entry", .fail(URLError(.timedOut)), 1),
            ("a 400 the server will repeat drops it", .fail(UltraRefusal(status: 400, reason: "invalid_feed_url")), 0),
        ]
        for row in rows {
            let world = World()
            world.now = f.t0.addingTimeInterval(60)
            let outbox = makeOutbox(try makeDefaults(), world)
            outbox.record(feedUrl: f.followed.feedUrl)
            let api = FakeUnfollowAPI(answer: row.answer)

            await outbox.drain(using: api, boundTo: Self.account, follows: [f.followed], libraryKeys: [])

            let calls = await api.unfollows
            XCTAssertEqual(calls.count, 1, "\(row.name): one call")
            XCTAssertEqual(outbox.pending.count, row.pending, row.name)
        }
    }

    /// A transport error stops the drain: the entries behind it wait too.
    func test_drain_stopsAtTheFirstKeptFailure_oldestFirst() async throws {
        let f = try follows()
        let world = World()
        world.now = f.t0.addingTimeInterval(60)
        let outbox = makeOutbox(try makeDefaults(), world)
        let second = UltraFollow(feedUrl: "https://feeds.example.com/other.xml", createdAt: f.t0, pausedSince: nil)
        outbox.record(feedUrl: f.followed.feedUrl)
        outbox.record(feedUrl: second.feedUrl)
        let api = FakeUnfollowAPI(answer: .fail(URLError(.notConnectedToInternet)))

        await outbox.drain(using: api, boundTo: Self.account, follows: [f.followed, second], libraryKeys: [])

        let calls = await api.unfollows
        XCTAssertEqual(calls, [f.followed.feedUrl], "the oldest first, and the drain stops at its failure")
        XCTAssertEqual(outbox.pending.map(\.feedUrl), [f.followed.feedUrl, second.feedUrl])
        // Control: with a network, the same drain ends both, in order.
        await api.setAnswer(.removed(true))
        await outbox.drain(using: api, boundTo: Self.account, follows: [f.followed, second], libraryKeys: [])
        let after = await api.unfollows
        XCTAssertEqual(after, [f.followed.feedUrl, f.followed.feedUrl, second.feedUrl])
        XCTAssertEqual(outbox.pending, [])
    }

    func test_drain_sendsNothing_whileUltraIsOff_orForAnotherAccount_orWhenCancelled() async throws {
        let f = try follows()
        enum Gate { case off, otherAccount, cancelled, noClient }
        let rows: [(name: String, gate: Gate)] = [
            ("Ultra is off", .off), ("bound to another account", .otherAccount), ("cancelled", .cancelled), ("no client", .noClient),
        ]
        for row in rows {
            let world = World()
            world.now = f.t0.addingTimeInterval(60)
            let outbox = makeOutbox(try makeDefaults(), world)
            outbox.record(feedUrl: f.followed.feedUrl)
            let api = FakeUnfollowAPI()
            world.enabled = row.gate != .off
            let bound = row.gate == .otherAccount ? Self.otherAccount : Self.account
            let client: (any UltraAPI)? = row.gate == .noClient ? nil : api
            let task = Task { @MainActor in
                await outbox.drain(using: client, boundTo: bound, follows: [f.followed], libraryKeys: [])
            }
            if row.gate == .cancelled { task.cancel() }
            await task.value

            let calls = await api.unfollows
            XCTAssertEqual(calls, [], row.name)
            XCTAssertEqual(outbox.pending.count, 1, "\(row.name): the entry waits")
            // Control: the gate lifted, the same outbox sends it.
            world.enabled = true
            await outbox.drain(using: api, boundTo: Self.account, follows: [f.followed], libraryKeys: [])
            let after = await api.unfollows
            XCTAssertEqual(after, [f.followed.feedUrl], "\(row.name): control")
        }
    }

    /// The account changes while a DELETE is on the wire: the loop ends, and the next entry is not sent through the first account's
    /// client for the second account.
    func test_drain_stops_whenTheAccountChangesMidDrain() async throws {
        let f = try follows()
        let world = World()
        world.now = f.t0.addingTimeInterval(60)
        let outbox = makeOutbox(try makeDefaults(), world)
        let second = UltraFollow(feedUrl: "https://feeds.example.com/other.xml", createdAt: f.t0, pausedSince: nil)
        outbox.record(feedUrl: f.followed.feedUrl)
        outbox.record(feedUrl: second.feedUrl)
        let api = FakeUnfollowAPI()
        await api.onCall { @MainActor in world.account = Self.otherAccount }

        await outbox.drain(using: api, boundTo: Self.account, follows: [f.followed, second], libraryKeys: [])

        let calls = await api.unfollows
        XCTAssertEqual(calls, [f.followed.feedUrl], "no second DELETE once the account moved")
        world.account = Self.account
        XCTAssertEqual(outbox.pending.map(\.feedUrl), [second.feedUrl], "the first is settled, the second still owed to its account")
    }

    func test_theFeedKey_matchesTheServersFollow_acrossSpellings() async throws {
        let world = World()
        let outbox = makeOutbox(try makeDefaults(), world)
        world.now = Date(timeIntervalSince1970: 2_000_000_000)
        outbox.record(feedUrl: "HTTPS://Feeds.Example.com/show.xml/")
        let follow = UltraFollow(feedUrl: "https://feeds.example.com/show.xml", createdAt: Date(timeIntervalSince1970: 1_000_000_000),
                                 pausedSince: nil)
        let api = FakeUnfollowAPI()

        await outbox.drain(using: api, boundTo: Self.account, follows: [follow], libraryKeys: [])

        let calls = await api.unfollows
        XCTAssertEqual(calls, ["https://feeds.example.com/show.xml"], "one unfollow, sent with the follow's own address")
        XCTAssertEqual(outbox.pending, [])
    }
}

// MARK: - A defaults that remembers what was written to it

/// An isolated defaults suite that records each write the outbox makes (`set` and `removeObject`), so a test can say that a path wrote
/// nothing. Shared with `UltraAfterSyncPassTests`.
// Concurrency-safety: `UserDefaults` is itself thread-safe, and the one stored property is a lock-guarded value.
final class UltraRecordingDefaults: UserDefaults, @unchecked Sendable {
    private let log = OSAllocatedUnfairLock<[String]>(initialState: [])

    /// "set <key>" or "remove <key>", in the order written.
    var writes: [String] { log.withLock { $0 } }

    func resetWrites() { log.withLock { $0 = [] } }

    override func set(_ value: Any?, forKey defaultName: String) {
        // `removeObject` reaches `set` with nil: that is one write, logged by `removeObject`.
        if value != nil { log.withLock { $0.append("set \(defaultName)") } }
        super.set(value, forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        log.withLock { $0.append("remove \(defaultName)") }
        super.removeObject(forKey: defaultName)
    }
}

// MARK: - The fake API

/// An `UltraAPI` that records `unfollow` and answers as scripted. Every other method is unused here and throws.
private actor FakeUnfollowAPI: UltraAPI {
    struct Unplanned: Error {}
    enum Answer: Sendable {
        case removed(Bool)
        case fail(any Error & Sendable)
    }

    private(set) var unfollows: [String] = []
    private var answer: Answer
    private var hook: (@MainActor @Sendable () -> Void)?

    init(answer: Answer = .removed(true)) { self.answer = answer }

    func setAnswer(_ answer: Answer) { self.answer = answer }
    /// Runs on the main actor during each call, before it answers.
    func onCall(_ hook: @escaping @MainActor @Sendable () -> Void) { self.hook = hook }

    func unfollow(feedUrl: String) async throws -> Bool {
        unfollows.append(feedUrl)
        if unfollows.count > 40 {
            XCTFail("more than 40 unfollows: the drain is looping")
            return true
        }
        if let hook { await hook() }
        switch answer {
        case .removed(let removed): return removed
        case .fail(let error): throw error
        }
    }

    func unlock(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer { throw Unplanned() }
    func feedEpisodes(feedUrl: String) async throws -> UltraFeedEpisodes { throw Unplanned() }
    func episode(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer? { throw Unplanned() }
    func requests(limit: Int) async throws -> UltraRequestsAnswer { throw Unplanned() }
    func credits() async throws -> UltraCredits { throw Unplanned() }
    func follows() async throws -> [UltraFollow] { throw Unplanned() }
    func follow(feedUrl: String) async throws -> UltraFollow { throw Unplanned() }
    func clipPlayed(clipId: String, at: Date) async throws { throw Unplanned() }
    func showcase() async throws -> [UltraShowcaseFeed] { throw Unplanned() }
}

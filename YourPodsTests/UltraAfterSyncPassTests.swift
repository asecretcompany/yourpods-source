import XCTest
import SwiftData
import os
@testable import YourPods

/// The after-sync pass: in Ultra-only mode, and only then, `PodcastManager.refreshAndSync`
/// drains Ultra's done marks and ratings through the Ultra-only client once the profile's orchestrator has returned.
///
/// The Ultra server is a `URLProtocol` under a real `YourPodsProClient` and a real `UltraAccountClient`, because the resolver
/// hands out the real facade and nothing narrower. A call is a request that reached it, named `clipPlayed` or `submitVote`.
@MainActor
final class UltraAfterSyncPassTests: XCTestCase {

    private static let yourPods = UltraOnlyWireWorld.yourPods
    private static let gPodder = UltraOnlyWireWorld.gPodder
    private static let vault = UltraOnlyWireWorld.vault
    private static let email = UltraOnlyWireWorld.email

    /// What a full pass sends for two owed marks and one owed vote: the marks first, then the vote.
    private static let fullPass = ["clipPlayed", "clipPlayed", "submitVote"]

    override func setUp() async throws {
        try await super.setUp()
        UltraPassURLProtocol.reset()
    }

    override func tearDown() async throws {
        UltraPassURLProtocol.reset()
        try await super.tearDown()
    }

    private func makeRig(active: ServerProfile?, mode: String?, marks: Int = 2, votes: Int = 1, followsMode: Bool = false,
                         extraSaved: [ServerProfile] = []) throws -> UltraAfterSyncRig {
        try UltraAfterSyncRig(test: self, active: active, mode: mode, marks: marks, votes: votes, followsMode: followsMode,
                              extraSaved: extraSaved)
    }

    /// A second YourPods account the mode can move to.
    private static let secondYourPods = ServerProfile(name: "YourPods 2", baseUrl: "https://sync.yourpods.app",
                                                      username: "Second@Example.com", profileType: .yourpodsPro)
    private static let secondEmail = "second@example.com"

    // MARK: - When it runs

    /// (active profile, mode) -> the calls that reach the Ultra server, for two owed marks and one owed vote.
    func test_run_table() async throws {
        let yp = Self.yourPods
        let rows: [(name: String, active: ServerProfile?, mode: String?, calls: [String])] = [
            ("gPodder, Ultra-only", Self.gPodder, yp.id, Self.fullPass),
            ("Vault, Ultra-only", Self.vault, yp.id, Self.fullPass),
            ("no active profile, Ultra-only", nil, yp.id, Self.fullPass),
            ("gPodder, mode absent", Self.gPodder, nil, []),
            ("Vault, mode absent", Self.vault, nil, []),
            ("YourPods active, mode absent", yp, nil, []),
            ("YourPods active, mode names it: ProSyncOrchestrator's job", yp, yp.id, []),
            ("gPodder, mode names a profile that is gone", Self.gPodder, "gone", []),
        ]
        for row in rows {
            UltraPassURLProtocol.reset()
            let rig = try makeRig(active: row.active, mode: row.mode)
            await rig.pass.run()
            XCTAssertEqual(UltraPassURLProtocol.calls, row.calls, row.name)
            // What was not sent is still owed, and what was sent is settled.
            XCTAssertEqual(rig.owedMarks, row.calls.isEmpty ? 2 : 0, "\(row.name): done marks still owed")
            XCTAssertEqual(rig.owedVotes, row.calls.isEmpty ? 1 : 0, "\(row.name): votes still owed")
            // The sweep of expired unfollows reads the defaults and, with no unfollow list stored, writes nothing, mode or no mode.
            XCTAssertEqual(rig.unfollowDefaults.writes, [], "\(row.name): nothing is written to the unfollow outbox's defaults")
        }
    }

    // MARK: - Expired unfollows are swept once

    /// An unfollow list for `account` whose one entry was removed `days` ago, as the outbox stores it. Written straight to the rig's
    /// defaults, then the write log is cleared so a later test of "writes" sees only the pass's own.
    private func oweStoredUnfollow(_ rig: UltraAfterSyncRig, account: String, daysAgo days: Double) throws {
        let entry = UltraPendingUnfollow(feedKey: "feeds.example.com/gone.xml", feedUrl: "https://feeds.example.com/gone.xml",
                                         removedAt: Date().addingTimeInterval(-days * 24 * 60 * 60))
        rig.unfollowDefaults.set(try JSONEncoder().encode([entry]), forKey: "ultraUnfollowOutbox_\(account)")
        rig.unfollowDefaults.resetWrites()
    }

    private func hasStoredUnfollows(_ rig: UltraAfterSyncRig, account: String) -> Bool {
        rig.unfollowDefaults.object(forKey: "ultraUnfollowOutbox_\(account)") != nil
    }

    /// The first `run()` of a pass removes an account's expired list from the defaults before it looks at the mode, so a listener who
    /// never comes back (and so has no mode) is swept too, and sends nothing. A list that is not expired stays. Later runs of the
    /// same pass sweep no more: once per process.
    func test_run_sweepsExpiredUnfollowLists_beforeTheModeGuard_andOnlyOncePerPass() async throws {
        let gone = "gone@example.com"
        let rows: [(name: String, active: ServerProfile?, mode: String?, calls: [String])] = [
            ("gPodder, mode absent", Self.gPodder, nil, []),
            ("Vault, mode absent", Self.vault, nil, []),
            ("YourPods active, mode absent", Self.yourPods, nil, []),
            ("control: gPodder, Ultra-only", Self.gPodder, Self.yourPods.id, Self.fullPass),
        ]
        for row in rows {
            UltraPassURLProtocol.reset()
            let rig = try makeRig(active: row.active, mode: row.mode)
            try oweStoredUnfollow(rig, account: gone, daysAgo: 31)
            try oweStoredUnfollow(rig, account: "young@example.com", daysAgo: 29)

            await rig.pass.run()

            XCTAssertFalse(hasStoredUnfollows(rig, account: gone), "\(row.name): the expired list is removed")
            XCTAssertTrue(hasStoredUnfollows(rig, account: "young@example.com"), "\(row.name): a list that is not expired stays")
            XCTAssertEqual(UltraPassURLProtocol.calls, row.calls, "\(row.name): the sweep sends nothing")
            XCTAssertEqual(rig.unfollowDefaults.writes, ["remove ultraUnfollowOutbox_\(gone)"], "\(row.name): that is the one write")

            // A list that expires later is not swept by this pass again, however often it runs.
            try oweStoredUnfollow(rig, account: "later@example.com", daysAgo: 31)
            await rig.pass.run()
            await rig.pass.run()
            XCTAssertTrue(hasStoredUnfollows(rig, account: "later@example.com"), "\(row.name): the sweep runs once per pass")
            XCTAssertEqual(rig.unfollowDefaults.writes, [], "\(row.name): and the later runs write nothing")
        }
    }

    // MARK: - Cancellation

    func test_run_stopsQuietly_whenCancelledBeforeADrain() async throws {
        // Cancelled before it starts: nothing is sent and every entry is still owed.
        let before = try makeRig(active: Self.gPodder, mode: Self.yourPods.id)
        let task = Task { @MainActor in await before.pass.run() }
        task.cancel()
        await task.value
        XCTAssertEqual(UltraPassURLProtocol.calls, [], "a pass cancelled before it starts sends nothing")
        XCTAssertEqual([before.owedMarks, before.owedVotes], [2, 1])
        // The outboxes stop themselves when cancelled, so the pass's own checks show only in whether it went on to ask for them.
        XCTAssertEqual([before.reads.played, before.reads.votes], [0, 0], "and it does not so much as reach for either outbox")
        // Control: the same world, not cancelled, sends everything, so the empty list above is the cancellation's doing.
        await before.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, Self.fullPass)
        XCTAssertEqual([before.reads.played, before.reads.votes], [1, 1], "control: an uncancelled pass reaches for each outbox once")

        // Cancelled from inside the first post: the vote drain never starts.
        UltraPassURLProtocol.reset()
        let during = try makeRig(active: Self.gPodder, mode: Self.yourPods.id)
        let running = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        UltraPassURLProtocol.setOnRequest { name in
            if name == "clipPlayed" { running.withLock { $0 }?.cancel() }
        }
        let second = Task { @MainActor in await during.pass.run() }
        running.withLock { $0 = second }
        await second.value
        XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed"], "the cancelled drain posts nothing more and the vote drain does not start")
        XCTAssertEqual(during.owedVotes, 1, "the vote is still owed")
        XCTAssertEqual([during.reads.played, during.reads.votes], [1, 0], "the vote outbox is never reached for: the pass's own check stops it")
    }

    // MARK: - The Ultra client's own 429 pause

    func test_run_waits_whileTheUltraBackoffIsRunning() async throws {
        let rig = try makeRig(active: Self.gPodder, mode: Self.yourPods.id)
        rig.resolver.backoff.note(retryAfterSec: 30)
        await rig.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, [], "nothing is sent while the Ultra client's 429 pause runs")
        XCTAssertEqual([rig.owedMarks, rig.owedVotes], [2, 1])
        // Control: the pause over, the same pass sends.
        rig.resolver.backoff.clear()
        await rig.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, Self.fullPass)
    }

    /// A 429 on a done mark pauses the Ultra client (through the facade's hook), and the vote drain, which would meet the same
    /// limiter, waits for the next sync.
    func test_run_doesNotStartTheVotes_afterAMarkMeetsA429() async throws {
        let rig = try makeRig(active: Self.gPodder, mode: Self.yourPods.id)
        UltraPassURLProtocol.script("clipPlayed", .rateLimited(retryAfter: 30))
        await rig.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed"], "the first 429 stops the mark drain, and the votes do not start")
        XCTAssertTrue(rig.resolver.backoff.isBlocked(), "precondition: the 429 reached the Ultra client's own pause")
        XCTAssertEqual([rig.owedMarks, rig.owedVotes], [2, 1], "everything is still owed")
        // Control: the 429 gone and the pause over, the next pass sends everything.
        UltraPassURLProtocol.script("clipPlayed", .ok)
        rig.resolver.backoff.clear()
        await rig.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls.suffix(3), Self.fullPass[...])
    }

    // MARK: - The account at the start

    /// The mode clears while the first mark is on the wire: the outbox's own account check ends its loop, and the vote drain finds no
    /// client. Entries filed for the account stay owed for it.
    func test_run_bindsTheDrainsToTheAccountAtItsStart() async throws {
        let rig = try makeRig(active: Self.gPodder, mode: Self.yourPods.id, followsMode: true)
        let clear = rig.clearMode
        UltraPassURLProtocol.setOnRequest { name in
            if name == "clipPlayed" { clear() }
        }
        await rig.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed"], "no further call once the account the pass started for is gone")
        // Control: the entries are still owed to that account, and the same pass sends them once it is back.
        UltraPassURLProtocol.setOnRequest(nil)
        rig.setMode(Self.yourPods.id)
        XCTAssertEqual([rig.owedMarks, rig.owedVotes], [1, 1], "the first mark was sent; the second and the vote are still owed")
        await rig.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed", "clipPlayed", "submitVote"])
    }

    /// The outboxes lag: they still read the first account while the mode moves to a second saved YourPods account during the first
    /// post, so the vote drain would be handed the second account's client for the first account's votes. The pass checks that the
    /// account it started for is still the Ultra account before each drain, and sends the votes nowhere.
    func test_run_sendsNoVote_whenTheModeMovesToAnotherAccount_whileTheOutboxesStayOnTheFirst() async throws {
        let rig = try makeRig(active: Self.gPodder, mode: Self.yourPods.id, extraSaved: [Self.secondYourPods])
        let move = rig.switchMode
        let second = Self.secondYourPods.id
        UltraPassURLProtocol.setOnRequest { name in
            if name == "clipPlayed" { move(second) }
        }
        await rig.pass.run()
        // The second mark still goes through the first account's own client, which the drain holds; the votes are not sent at all.
        XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed", "clipPlayed"], "no vote of the first account goes through the second account's client")
        XCTAssertEqual(rig.owedVotes, 1, "the vote is still owed")
        // Control: the mode back on the first account, the same pass sends it.
        UltraPassURLProtocol.setOnRequest(nil)
        rig.setMode(Self.yourPods.id)
        await rig.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed", "clipPlayed", "submitVote"])
    }

    /// The other divergence: the outboxes move to another account during the first post and the resolver, and so the client, stays.
    /// Only `boundTo:` stops the vote drain from sending the other account's vote through the first account's client.
    func test_run_boundsTheVoteDrainToTheAccountItStartedFor_whenTheOutboxesMoveToAnotherAccount() async throws {
        let rig = try makeRig(active: Self.gPodder, mode: Self.yourPods.id, extraSaved: [Self.secondYourPods])
        rig.oweVote(.topics, under: Self.secondEmail)
        XCTAssertEqual(rig.owedVotes(under: Self.secondEmail), 1, "precondition: the second account owes a vote")
        let move = rig.setOutboxAccount
        let second = Self.secondEmail
        UltraPassURLProtocol.setOnRequest { name in
            if name == "clipPlayed" { move(second) }
        }
        await rig.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed"],
                       "the pass started for the first account: nothing goes out for the second, and the first account's client is the one in hand")
        XCTAssertEqual(rig.owedVotes(under: Self.secondEmail), 1, "the second account's vote is still owed")
        // Control: the outboxes back on the first account, the same pass sends its mark and vote.
        UltraPassURLProtocol.setOnRequest(nil)
        rig.setOutboxAccount(Self.email)
        await rig.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed", "clipPlayed", "submitVote"])
    }

    // MARK: - The unfollows

    /// The fixture's followed show, as `ultra-follows-response` lists it.
    private static func fixtureFollows() throws -> [UltraFollow] {
        try JSONDecoder().decode(UltraFollowsAnswer.self, from: UltraFixtures.data("ultra-follows-response")).follows
    }
    private static let followedShow = "https://feeds.example.com/show.xml"

    /// (mode, follows loaded) → the calls, what is still owed, and whether the follows read was asked for again. The unfollow drain
    /// runs third, after the marks and the votes, and only with the mode in effect.
    func test_run_drainsTheUnfollowsThird_andAsksForTheFollowsAgain_whenOneLeft() async throws {
        let follows = try Self.fixtureFollows()
        let rows: [(name: String, mode: String?, follows: [UltraFollow]?, calls: [String], owed: Int, signals: Int)] = [
            ("Ultra-only, follows loaded", Self.yourPods.id, follows, Self.fullPass + ["unfollow"], 0, 1),
            ("Ultra-only, follows not loaded yet: kept", Self.yourPods.id, nil, Self.fullPass, 1, 0),
            ("mode absent", nil, follows, [], 1, 0),
        ]
        for row in rows {
            UltraPassURLProtocol.reset()
            let rig = try UltraAfterSyncRig(test: self, active: Self.gPodder, mode: row.mode, marks: 2, votes: 1,
                                            unfollowsOwed: [Self.followedShow])
            rig.inputs.follows = row.follows
            await rig.pass.run()
            XCTAssertEqual(UltraPassURLProtocol.calls, row.calls, row.name)
            XCTAssertEqual(rig.unfollows.pending.count, row.owed, "\(row.name): unfollows still owed")
            XCTAssertEqual(rig.inputs.unfollowedSignals, row.signals, "\(row.name): the follows list is read again only when one left")
        }
    }

    /// With no active profile this device's library is not known (`libraryKeys` is nil), so the unfollow drain does not run at all:
    /// a show subscribed again could not be told from one still gone. Nothing is sent and nothing is dropped; the entries wait for a
    /// sync with an active profile. An empty library is known, and drains as before.
    func test_run_leavesTheUnfollowsOwed_whenThereIsNoActiveProfile() async throws {
        let follows = try Self.fixtureFollows()
        let rows: [(name: String, library: Set<String>?, calls: [String], owed: Int, reads: Int)] = [
            ("no active profile: not known", nil, Self.fullPass, 1, 0),
            ("control: an empty library", [], Self.fullPass + ["unfollow"], 0, 1),
            ("control: the show is in the library again", [try XCTUnwrap(UltraFeedKey.key(Self.followedShow))], Self.fullPass, 0, 1),
        ]
        for row in rows {
            UltraPassURLProtocol.reset()
            let rig = try UltraAfterSyncRig(test: self, active: nil, mode: Self.yourPods.id, marks: 2, votes: 1,
                                            unfollowsOwed: [Self.followedShow])
            rig.inputs.follows = follows
            let library = row.library
            rig.inputs.libraryKeys = { library }
            await rig.pass.run()
            XCTAssertEqual(UltraPassURLProtocol.calls, row.calls, row.name)
            XCTAssertEqual(rig.unfollows.pending.count, row.owed, "\(row.name): unfollows still owed")
            // The first run of a pass reaches for the unfollow outbox once to sweep it; the rest is the drain's.
            XCTAssertEqual(rig.reads.unfollows, 1 + row.reads, "\(row.name): whether the unfollow outbox was reached for, after the sweep's one")
        }
    }

    /// The same through a real sync and the app's own library closure (`readsTheLibrary`): with no active profile the owed unfollow
    /// waits; with Vault active it is sent.
    func test_aSync_withNoActiveProfile_leavesTheUnfollowsOwed_andWithOneEndsTheFollow() async throws {
        let follows = try Self.fixtureFollows()
        let rows: [(name: String, active: ServerProfile?, calls: [String], owed: Int)] = [
            ("no active profile", nil, [], 1),
            ("Vault active", Self.vault, ["unfollow"], 0),
        ]
        for row in rows {
            UltraPassURLProtocol.reset()
            let harness = try await UltraSyncHarness(test: self, active: row.active, client: nil, feedFetcher: UltraPassSilentFetcher())
            let rig = try makeRig(active: row.active, mode: Self.yourPods.id, marks: 0, votes: 0)
            rig.unfollows.record(feedUrl: Self.followedShow, account: Self.email)
            rig.inputs.follows = follows
            rig.readsTheLibrary(of: harness.manager)
            harness.manager.afterSyncPass = { await rig.pass.run() }
            XCTAssertEqual(harness.manager.activeProfileId == nil, row.active == nil, "precondition, \(row.name)")

            _ = await harness.sync()

            XCTAssertEqual(UltraPassURLProtocol.calls, row.calls, row.name)
            XCTAssertEqual(rig.unfollows.pending.count, row.owed, "\(row.name): unfollows still owed")
        }
    }

    /// The pass's own checks stand before the third drain too: a cancellation that lands during the vote, or a mode that clears
    /// then, keeps it from asking for the unfollow outbox at all.
    func test_run_doesNotStartTheUnfollows_whenCancelledOrTheModeClearsDuringTheVotes() async throws {
        let follows = try Self.fixtureFollows()
        // Cancelled from inside the vote post.
        let cancelled = try UltraAfterSyncRig(test: self, active: Self.gPodder, mode: Self.yourPods.id, marks: 2, votes: 1,
                                              unfollowsOwed: [Self.followedShow])
        cancelled.inputs.follows = follows
        let running = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        UltraPassURLProtocol.setOnRequest { name in
            if name == "submitVote" { running.withLock { $0 }?.cancel() }
        }
        let task = Task { @MainActor in await cancelled.pass.run() }
        running.withLock { $0 = task }
        await task.value
        XCTAssertEqual(UltraPassURLProtocol.calls, Self.fullPass, "cancelled: no unfollow")
        XCTAssertEqual(cancelled.reads.unfollows, 1, "cancelled: only the first run's sweep reached for the unfollow outbox, never the drain")
        XCTAssertEqual(cancelled.unfollows.pending.count, 1)

        // The mode clears during the vote post.
        UltraPassURLProtocol.reset()
        let cleared = try UltraAfterSyncRig(test: self, active: Self.gPodder, mode: Self.yourPods.id, marks: 2, votes: 1,
                                            unfollowsOwed: [Self.followedShow])
        cleared.inputs.follows = follows
        let clear = cleared.clearMode
        UltraPassURLProtocol.setOnRequest { name in
            if name == "submitVote" { clear() }
        }
        await cleared.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, Self.fullPass, "the mode gone: no unfollow")
        XCTAssertEqual(cleared.reads.unfollows, 1, "the mode gone: only the first run's sweep reached for the unfollow outbox, never the drain")
        // Control: the mode back, the same pass sends it.
        UltraPassURLProtocol.setOnRequest(nil)
        cleared.setMode(Self.yourPods.id)
        await cleared.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, Self.fullPass + ["unfollow"])
        XCTAssertEqual(cleared.unfollows.pending.count, 0)
    }

    // MARK: - The time budget

    /// A hung Ultra server must not hold the listener's sync: the pass stops starting work at its budget, and the request on the wire
    /// is cancelled then. Nothing that was not sent is lost: every mark, vote and unfollow is still owed for the next sync.
    func test_run_endsAtTheBudget_whenARequestNeverAnswers_andEverythingStaysOwed() async throws {
        // Which request hangs when the budget runs out: a done mark, a vote, or an unfollow (each outbox's own cancellation handling).
        let rows: [(name: String, marks: Int, votes: Int, hung: String, owed: [Int])] = [
            ("a done mark on the wire", 2, 1, "clipPlayed", [2, 1, 1]),
            ("a vote on the wire", 0, 1, "submitVote", [0, 1, 1]),
            ("an unfollow on the wire", 0, 0, "unfollow", [0, 0, 1]),
        ]
        for row in rows {
            UltraHeldURLProtocol.reset()
            let timer = UltraBudgetTimer()
            // The budget runs out while the first request is on the wire.
            UltraHeldURLProtocol.setOnRequest { _ in timer.expire() }
            let rig = try UltraAfterSyncRig(test: self, active: Self.gPodder, mode: Self.yourPods.id, marks: row.marks, votes: row.votes,
                                            unfollowsOwed: [Self.followedShow], protocolClass: UltraHeldURLProtocol.self,
                                            sleep: { try await timer.sleep($0) })
            rig.inputs.follows = try Self.fixtureFollows()

            let ended = expectation(description: "\(row.name): the pass ended at its budget")
            let running = Task { @MainActor in
                await rig.pass.run()
                ended.fulfill()
            }
            await fulfillment(of: [ended], timeout: 5)
            // Only a pass that did not stop at its budget is still waiting here: fail what it holds, so the test ends either way.
            UltraHeldURLProtocol.failEverything()
            await running.value

            XCTAssertEqual(UltraHeldURLProtocol.calls, [row.hung], "\(row.name): one request went out, and nothing was started after the budget")
            XCTAssertEqual(timer.asked, [.seconds(10)], "\(row.name): the budget is ten seconds")
            XCTAssertEqual([rig.owedMarks, rig.owedVotes, rig.unfollows.pending.count], row.owed, "\(row.name): every entry is still owed")
        }
        UltraHeldURLProtocol.reset()
    }

    /// With the mode absent, or under a YourPods profile, the pass returns before it starts anything: no budget timer either.
    func test_run_startsNoBudgetTimer_unlessTheModeIsInEffect() async throws {
        let rows: [(name: String, active: ServerProfile?, mode: String?, timers: Int)] = [
            ("gPodder, mode absent", Self.gPodder, nil, 0),
            ("Vault, mode absent", Self.vault, nil, 0),
            ("YourPods active, mode names it", Self.yourPods, Self.yourPods.id, 0),
            ("control: gPodder, Ultra-only", Self.gPodder, Self.yourPods.id, 1),
        ]
        for row in rows {
            UltraPassURLProtocol.reset()
            let timer = UltraBudgetTimer()
            // The timer task may first run after `run()` returns, so the control waits for it; a row with no timer has nothing to wait for.
            let asked = row.timers > 0 ? expectation(description: "\(row.name): the budget timer started") : nil
            if let asked { timer.onAsked = { asked.fulfill() } }
            let rig = try UltraAfterSyncRig(test: self, active: row.active, mode: row.mode, marks: 2, votes: 1,
                                            sleep: { try await timer.sleep($0) })
            await rig.pass.run()
            if let asked { await fulfillment(of: [asked], timeout: 5) }
            XCTAssertEqual(timer.asked.count, row.timers, row.name)
            XCTAssertEqual(UltraPassURLProtocol.calls, row.timers > 0 ? Self.fullPass : [], "\(row.name): what was sent")
        }
    }

    // MARK: - A drain that outlives the pass

    /// A Firebase token refresh in flight cannot be cancelled, so a drain can be stuck behind one past the budget. The pass returns at
    /// its budget anyway, and what is left behind is a cancelled drain: a later pass finds the outbox's own in-flight guard up and
    /// sends nothing twice, and when the token comes back the drain sends nothing.
    func test_run_returnsAtItsBudget_whileADrainThatIgnoresCancellationIsStillUnwinding() async throws {
        let gate = UltraTokenGate()
        addTeardownBlock { gate.release() }
        // The first pass's budget is the one the test spends; the second pass's never runs out, so it ends only when its drains do.
        let budgets = (spent: UltraBudgetTimer(), open: UltraBudgetTimer())
        let timers = OSAllocatedUnfairLock(initialState: 0)
        let rig = try UltraAfterSyncRig(test: self, active: Self.gPodder, mode: Self.yourPods.id, marks: 1, votes: 0, authProvider: gate,
                                        sleep: { duration in
            let nth = timers.withLock { $0 += 1; return $0 }
            try await (nth == 1 ? budgets.spent : budgets.open).sleep(duration)
        })
        let arrived = expectation(description: "the done mark's drain is waiting for its token")
        gate.onArrival = { arrived.fulfill() }
        let finished = expectation(description: "run returned")
        let first = Task { @MainActor in
            await rig.pass.run()
            finished.fulfill()
        }
        await fulfillment(of: [arrived], timeout: 5)
        budgets.spent.expire()
        let ended = await XCTWaiter().fulfillment(of: [finished], timeout: 5)
        guard ended == .completed else {
            gate.release()   // let the stuck drain go, so the test ends with this failure and not a hang
            await first.value
            XCTFail("run() was still waiting for a drain stuck behind a token refresh when its budget had run out")
            return
        }
        XCTAssertEqual(gate.arrivals, 1, "one token was asked for")
        XCTAssertEqual(UltraPassURLProtocol.calls, [], "nothing is on the wire while the token is out")
        XCTAssertEqual(rig.reads.votes, 0, "nothing starts after the budget: the vote outbox is never reached for")
        XCTAssertEqual(budgets.spent.asked, [.seconds(10)], "the budget is ten seconds")
        XCTAssertEqual(rig.owedMarks, 1, "the mark is still owed")

        // A second sync while the first drain is still stuck: the outbox's own in-flight guard turns its drain away.
        await rig.pass.run()
        XCTAssertEqual(rig.reads.played, 2, "precondition: the second pass reached the done mark outbox")
        XCTAssertEqual(gate.arrivals, 1, "the guard sends nothing twice: no second token was asked for")
        XCTAssertEqual(UltraPassURLProtocol.calls, [])

        // The token comes back. The drain was cancelled at the budget, so it sends nothing and keeps the mark; a later pass sends
        // it once, which it can only do once the first drain has unwound. Its own token is the second one asked for.
        gate.release()
        let deadline = ContinuousClock.now + .seconds(10)
        while rig.owedMarks > 0, ContinuousClock.now < deadline { await rig.pass.run() }
        XCTAssertEqual(rig.owedMarks, 0, "the mark was sent in the end")
        XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed"], "and sent once")
        XCTAssertEqual(gate.arrivals, 2, "by the later pass: the drain that outlived the first pass sent nothing when its token came back")
    }

    /// The caller's own cancellation ends the pass at once too, with the drains cancelled and not waited for.
    func test_run_returnsAtOnce_whenTheCallerIsCancelled_whileADrainThatIgnoresCancellationIsStillUnwinding() async throws {
        let gate = UltraTokenGate()
        addTeardownBlock { gate.release() }
        let timer = UltraBudgetTimer()   // its budget never runs out
        let rig = try UltraAfterSyncRig(test: self, active: Self.gPodder, mode: Self.yourPods.id, marks: 1, votes: 1, authProvider: gate,
                                        sleep: { try await timer.sleep($0) })
        let arrived = expectation(description: "the done mark's drain is waiting for its token")
        gate.onArrival = { arrived.fulfill() }
        let finished = expectation(description: "run returned")
        let running = Task { @MainActor in
            await rig.pass.run()
            finished.fulfill()
        }
        await fulfillment(of: [arrived], timeout: 5)
        running.cancel()
        let ended = await XCTWaiter().fulfillment(of: [finished], timeout: 5)
        guard ended == .completed else {
            gate.release()
            await running.value
            XCTFail("run() was still waiting for a drain stuck behind a token refresh after its caller was cancelled")
            return
        }
        XCTAssertEqual(gate.arrivals, 1)
        XCTAssertEqual(UltraPassURLProtocol.calls, [])
        XCTAssertEqual(rig.reads.votes, 0, "the cancelled drain never goes on to the votes")
        XCTAssertEqual([rig.owedMarks, rig.owedVotes], [1, 1], "everything is still owed")

        // Control: the token back and the pass not cancelled, the same world sends everything once. The order is the guard's: while the
        // first drain unwinds, a pass skips the done marks and sends the vote.
        gate.release()
        let deadline = ContinuousClock.now + .seconds(10)
        while rig.owedMarks + rig.owedVotes > 0, ContinuousClock.now < deadline { await rig.pass.run() }
        XCTAssertEqual(UltraPassURLProtocol.calls.sorted(), ["clipPlayed", "submitVote"])
        XCTAssertEqual([rig.owedMarks, rig.owedVotes], [0, 0])
    }

    /// What keeps a drain that outlives the pass from sending after a sign-out or an account change: the drain is a cancelled task, and
    /// `YourPodsProClient` does not hand a request to the transport once the task that builds it was cancelled while its token was
    /// out (a Firebase token refresh cannot be cancelled, so the token comes back late). Without that check URLSession starts the
    /// load of a cancelled task anyway, which the first version of this test measured: 37 of 40 rounds reached the URL protocol.
    /// Each round is one request; round 0 is the control, whose task is not cancelled and whose request does arrive.
    func test_aRequestWhoseTaskIsCancelled_whileItsTokenIsOut_neverReachesTheWire() async throws {
        for round in 0..<40 {
            UltraPassURLProtocol.reset()
            let gate = UltraTokenGate()
            let client = Self.client(authProvider: gate)
            let arrived = expectation(description: "round \(round): the request is waiting for its token")
            gate.onArrival = { arrived.fulfill() }
            let request = Task { try await client.clipPlayed(clipId: Self.momentClip, at: Date()) }
            await fulfillment(of: [arrived], timeout: 5)
            if round > 0 { request.cancel() }
            gate.release()
            let outcome = await request.result
            if round == 0 {
                XCTAssertNoThrow(try outcome.get(), "control: a request that is not cancelled goes out")
                XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed"], "control: and reaches the server")
                continue
            }
            XCTAssertThrowsError(try outcome.get(), "round \(round): a cancelled request does not succeed") { error in
                XCTAssertEqual(error as? YourPodsProError, .requestCancelled,
                               "round \(round): it ends as every cancelled request does, so its caller keeps the entry")
            }
            XCTAssertEqual(UltraPassURLProtocol.calls, [], "round \(round): nothing reached the wire after the cancel")
        }
    }

    /// The same rule for the resend after a 401: its force-refreshed token is a second token that can come back late.
    func test_aRequestWhoseTaskIsCancelled_whileItsForcedTokenRefreshIsOut_isNotResent() async throws {
        for round in 0..<10 {
            UltraPassURLProtocol.reset()
            UltraPassURLProtocol.script("clipPlayed", .unauthorized)
            let gate = UltraTokenGate(holdsOnlyForcedRefreshes: true)
            let client = Self.client(authProvider: gate)
            let arrived = expectation(description: "round \(round): the resend is waiting for its token")
            gate.onArrival = { arrived.fulfill() }
            let request = Task { try await client.clipPlayed(clipId: Self.momentClip, at: Date()) }
            await fulfillment(of: [arrived], timeout: 5)
            if round > 0 { request.cancel() }
            gate.release()
            let outcome = await request.result
            XCTAssertThrowsError(try outcome.get(), "round \(round)")
            if round == 0 {
                XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed", "clipPlayed"], "control: a request that is not cancelled is resent once")
            } else {
                XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed"], "round \(round): the cancelled request is not resent")
            }
        }
    }

    private static let momentClip = "ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11"

    /// A real client over `UltraPassURLProtocol` whose tokens come from `authProvider`.
    private static func client(authProvider: any AuthProvider) -> YourPodsProClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UltraPassURLProtocol.self]
        return YourPodsProClient(baseUrl: "https://sync.yourpods.app", authProvider: authProvider, session: URLSession(configuration: config))
    }

    /// The sync's own outcome is settled before the pass runs: a cancel that lands while the pass waits, or a
    /// pass that ends at its budget, leaves a finished gPodder sync complete.
    func test_refreshAndSync_reportsAFinishedSyncComplete_whenThePassIsCancelledOrTimesOut() async throws {
        let profile = ServerProfile(name: "gPodder", baseUrl: "https://gpodder.example.test", username: "listener",
                                    deviceId: "test-device", profileType: .gpodder)

        // Cancelled while the pass runs.
        let cancelled = try await UltraSyncHarness(test: self, active: profile, client: GPodderOrchestratorSpy())
        var passes = 0
        cancelled.manager.afterSyncPass = {
            passes += 1
            cancelled.manager.cancelActiveSync()
        }
        let outcome = await cancelled.sync()
        XCTAssertEqual(passes, 1, "precondition: the pass ran inside the sync")
        XCTAssertTrue(outcome.completed, "a cancel during the pass does not undo a finished sync")
        XCTAssertFalse(outcome.serverHalfFailed)

        // Ends at its budget, with the request still on the wire.
        UltraHeldURLProtocol.reset()
        let timer = UltraBudgetTimer()
        UltraHeldURLProtocol.setOnRequest { _ in timer.expire() }
        let timedOut = try await UltraSyncHarness(test: self, active: profile, client: GPodderOrchestratorSpy())
        let rig = try UltraAfterSyncRig(test: self, active: profile, mode: Self.yourPods.id, marks: 2, votes: 1,
                                        protocolClass: UltraHeldURLProtocol.self, sleep: { try await timer.sleep($0) })
        timedOut.manager.afterSyncPass = { await rig.pass.run() }
        let ended = expectation(description: "the sync ended")
        let syncing = Task { @MainActor in
            let outcome = await timedOut.sync()
            ended.fulfill()
            return outcome
        }
        await fulfillment(of: [ended], timeout: 5)
        UltraHeldURLProtocol.failEverything()
        let afterBudget = await syncing.value
        XCTAssertEqual(UltraHeldURLProtocol.calls, ["clipPlayed"], "precondition: the pass ran inside the sync and its request hung")
        XCTAssertTrue(afterBudget.completed, "a pass that ends at its budget leaves the sync complete")
        XCTAssertNil(timedOut.manager.lastSyncError)
        XCTAssertEqual([rig.owedMarks, rig.owedVotes], [2, 1], "the entries wait for the next sync")
        UltraHeldURLProtocol.reset()
    }

    // MARK: - Through a real sync

    /// In Ultra-only mode beside Vault, an explicit unsubscribe of the library's only show ends its follow at the next
    /// sync. Vault reads the same per-profile set as every other profile.
    func test_aVaultUnsubscribeOfItsOnlyShow_endsTheFollow_atTheNextSync() async throws {
        let harness = try await UltraSyncHarness(test: self, active: Self.vault, client: nil, feedFetcher: UltraPassSilentFetcher())
        let rig = try makeRig(active: Self.vault, mode: Self.yourPods.id, marks: 0, votes: 0)
        rig.inputs.follows = try Self.fixtureFollows()
        rig.readsTheLibrary(of: harness.manager)
        rig.observeRemovals(on: harness.manager)
        harness.manager.afterSyncPass = { await rig.pass.run() }
        harness.context.insert(Podcast(url: Self.followedShow, title: "Show"))
        try harness.context.save()
        harness.manager.associateWithCurrentProfile(url: Self.followedShow)
        harness.manager.loadSubscriptions()
        let podcast = try XCTUnwrap(harness.manager.subscriptions.first { $0.url == Self.followedShow }, "precondition: the show is in the library")
        let removed = await harness.manager.removeSubscription(podcast)
        XCTAssertTrue(removed, "precondition: the unsubscribe went through")
        XCTAssertEqual(rig.unfollows.pending.map(\.feedUrl), [Self.followedShow], "the unsubscribe was recorded")

        _ = await harness.sync()

        XCTAssertEqual(UltraPassURLProtocol.calls, ["unfollow"], "the follow ended at the next sync")
        XCTAssertEqual(rig.unfollows.pending, [])
    }

    /// A drain that fails with no network leaves the sync as complete as it was: the pass has no error channel.
    func test_aFailingDrain_neverFailsTheSync() async throws {
        let spy = GPodderOrchestratorSpy()
        let profile = ServerProfile(name: "gPodder", baseUrl: "https://gpodder.example.test", username: "listener",
                                    deviceId: "test-device", profileType: .gpodder)
        let harness = try await UltraSyncHarness(test: self, active: profile, client: spy)
        let rig = try makeRig(active: profile, mode: Self.yourPods.id)
        harness.manager.afterSyncPass = { await rig.pass.run() }
        UltraPassURLProtocol.script("clipPlayed", .offline)
        UltraPassURLProtocol.script("submitVote", .offline)

        let outcome = await harness.sync()

        XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed", "submitVote"],
                       "precondition: the pass ran inside the sync, and each outbox stopped at its first failure")
        XCTAssertTrue(outcome.completed, "the sync counts as complete")
        XCTAssertFalse(outcome.serverHalfFailed)
        XCTAssertNil(harness.manager.lastSyncError, "no sync error is shown for an Ultra drain")
        XCTAssertEqual([rig.owedMarks, rig.owedVotes], [2, 1], "the entries wait for the next sync")

        // Control: the same world with a network sends them, so the failures above were the drain's, not the pass's absence.
        UltraPassURLProtocol.script("clipPlayed", .ok)
        UltraPassURLProtocol.script("submitVote", .ok)
        let next = await harness.sync()
        XCTAssertTrue(next.completed)
        XCTAssertEqual([rig.owedMarks, rig.owedVotes], [0, 0])
    }

    /// The hook sits after the orchestrator: what the profile's sync did is done when the pass starts, and the pass runs once.
    func test_refreshAndSync_runsThePassOnce_afterTheOrchestratorReturns() async throws {
        let spy = GPodderOrchestratorSpy()
        let profile = ServerProfile(name: "gPodder", baseUrl: "https://gpodder.example.test", username: "listener",
                                    deviceId: "test-device", profileType: .gpodder)
        let harness = try await UltraSyncHarness(test: self, active: profile, client: spy)
        var sawEpisodeActionsPulled: [Bool] = []
        harness.manager.afterSyncPass = { sawEpisodeActionsPulled.append(await spy.getEpisodeActionsCalled) }

        _ = await harness.sync()

        XCTAssertEqual(sawEpisodeActionsPulled, [true], "the pass ran once, after the gPodder orchestrator's last step")
    }

    /// The pass is the cycle's last step, so a slow Ultra server holds up nothing else: by the time it starts, the duration auto-hide
    /// sweep and the action-map prune have run (alert delivery is pinned in `PendingEpisodeWorkRecoveryTests`).
    func test_refreshAndSync_runsThePassAfterTheAutoHideSweepAndTheActionMapPrune() async throws {
        let spy = GPodderOrchestratorSpy()
        let profile = ServerProfile(name: "gPodder", baseUrl: "https://gpodder.example.test", username: "listener",
                                    deviceId: "test-device", profileType: .gpodder)
        // The first-ever subscription pull would read the spy's empty answer as a removal of the whole library.
        UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(profile.id)")
        let harness = try await UltraSyncHarness(test: self, active: profile, client: spy, feedFetcher: UltraPassSilentFetcher())
        let feed = "https://ultra-pass-order.example.com/feed"
        let guid = "ULTRA-PASS-ORDER-1"
        let podcast = Podcast(url: feed, title: "Order")
        harness.context.insert(podcast)
        let episode = Episode(guid: guid, title: "Old and unplayed", audioUrl: "https://ultra-pass-order.example.com/old.mp3",
                              pubDate: Calendar.current.date(byAdding: .day, value: -60, to: Date()), durationSeconds: 3600)
        episode.podcast = podcast
        harness.context.insert(episode)
        try harness.context.save()
        harness.manager.associateWithCurrentProfile(url: feed)
        harness.manager.loadSubscriptions()
        harness.settings.autoHideUnplayedEnabled = true
        harness.settings.autoHideUnplayedDays = 30
        // One entry for a podcast nobody follows, older than the 90-day cutoff: the prune drops it.
        let abandoned = EpisodeAction(podcast: "https://ultra-pass-order-gone.example.com/feed", episode: "https://ultra-pass-order-gone.example.com/ep.mp3",
                                      guid: "abandoned-guid", action: "play", timestamp: Int(Date().timeIntervalSince1970) - 120 * 86400,
                                      position: 100, started: 0, total: 3600, device: "test")
        UserDefaults.standard.set(try JSONEncoder().encode(["abandoned-guid": abandoned]), forKey: "episodeActionMap")
        harness.manager.loadActionMap()
        XCTAssertNotNil(harness.manager.actionMap["abandoned-guid"], "precondition: the entry is loaded")
        XCTAssertFalse(harness.manager.episodeActionSync.isHidden(guid: guid), "precondition: the episode is not hidden yet")

        var seen: [(hidden: Bool, pruned: Bool)] = []
        harness.manager.afterSyncPass = {
            seen.append((harness.manager.episodeActionSync.isHidden(guid: guid), harness.manager.actionMap["abandoned-guid"] == nil))
        }
        _ = await harness.sync()

        XCTAssertEqual(seen.count, 1, "precondition: the pass ran once")
        XCTAssertEqual(seen.first?.hidden, true, "the auto-hide sweep had run when the pass started")
        XCTAssertEqual(seen.first?.pruned, true, "and so had the action-map prune")
    }

    // MARK: - Where it lives (source scans)

    private func source(_ path: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
    }

    /// `text` on one line, whitespace collapsed and whole-line comments dropped, so a comment never separates two statements.
    private func flattened(_ text: String) -> String {
        text.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Guard 9: the pass belongs to `refreshAndSync`, so no orchestrator file may name it.
    func test_noOrchestratorFile_namesTheAfterSyncPass() throws {
        let sources = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Services/Sync"])
        XCTAssertFalse(sources.isEmpty, "precondition: the scan reads the sync sources")
        let naming = sources.filter { file in
            let code = String(SourceScanning.masked(file.text))
            return code.contains("afterSyncPass") || code.contains("UltraAfterSyncPass")
        }.map(\.path)
        XCTAssertEqual(naming, [], "an orchestrator must not run or name the after-sync pass")
    }

    /// The one call, in the one place: after the orchestrator, the auto-hide sweep, the action-map prune, alert delivery, the second
    /// lease guard and the outcome, directly before the outcome is returned. A slow Ultra server then holds up
    /// nothing but the end of the cycle, a cancellation that arrives while the pass waits cannot skip the steps before it, and nothing
    /// the pass does (a cancel, a timeout) changes what the sync reports.
    func test_podcastManager_callsThePassOnce_afterAlertDeliveryAndTheOutcome_directlyBeforeTheReturn() throws {
        let flat = flattened(try source("YourPods/YourPods/State/PodcastManager.swift"))
        let call = "if !Task.isCancelled { await self.afterSyncPass?() }"
        XCTAssertEqual(flat.components(separatedBy: "afterSyncPass?()").count - 1, 1, "exactly one call")
        XCTAssertEqual(flat.components(separatedBy: call).count - 1, 1, "and it is gated on the pipeline not being cancelled")
        let leaseGuard = "guard self.discoveryCoordinator.isCurrent(runLease), self.discoveryOwnerKey == runLease.ownerKey else { return SyncRunOutcome(conflicts: [], completed: false) }"
        let alerts = "await self.drainPendingNotificationWork(lease: runLease, settingsManager: settingsManager) } "
        let outcome = "let outcome = SyncRunOutcome(conflicts: conflicts, completed: !Task.isCancelled && !self.serverHalfFailedThisCycle && self.discoveryBindingFailureRunID != runID, serverHalfFailed: self.serverHalfFailedThisCycle)"
        XCTAssertEqual(flat.components(separatedBy: alerts + leaseGuard + " " + outcome + " " + call + " return outcome }").count - 1, 1,
                       "alert delivery, the second lease guard, the outcome, then the call, then the outcome is returned as it was settled")
        let sync = try XCTUnwrap(flat.range(of: "await orchestrator.sync("), "the orchestrator call moved")
        let autoHide = try XCTUnwrap(flat.range(of: "await autoHideUnplayedEpisodes(settingsManager: settingsManager"), "the auto-hide sweep moved")
        let prune = try XCTUnwrap(flat.range(of: "self.pruneActionMap() }"), "the prune moved")
        let at = try XCTUnwrap(flat.range(of: call))
        XCTAssertLessThan(sync.lowerBound, autoHide.lowerBound)
        XCTAssertLessThan(autoHide.lowerBound, prune.lowerBound)
        XCTAssertLessThan(prune.lowerBound, at.lowerBound, "the pass runs after the auto-hide sweep and the prune")
    }

    /// The app builds one pass, hands the sync entry point a weak reference to it and holds it itself: without a holder the
    /// closure's weak reference is nil and the pass silently never runs.
    func test_theApp_wiresThePass_andHoldsIt() throws {
        let flat = flattened(try source("YourPods/YourPods/YourPodsApp.swift"))
        let rows = [
            "let ultraAfterSyncPass = UltraAfterSyncPass( accounts: ultraAccounts, playedOutbox: { [weak player] in player?.ultraPlayedOutbox }, voteOutbox: { [weak player] in player?.ultraVoteOutbox }, unfollowOutbox: { [weak unfollows] in unfollows }, follows: { [weak ultra] in guard let ultra, ultra.followsLoaded else { return nil }; return ultra.follows }, libraryKeys: { [weak podcast] in guard let podcast, podcast.activeProfileId != nil else { return nil }; return Set(podcast.activeProfileSubscriptionUrls.compactMap(UltraFeedKey.key)) })",
            "ultraAfterSyncPass.onUnfollowed = { [weak ultra] in ultra?.scheduler.kick() }",
            // The removal hook records only with the mode in effect, under the Ultra-only account. Replicated word for
            // word by `UltraAfterSyncRig.observeRemovals`, which the orchestrator tests drive.
            "podcast.onSubscriptionsLeftLibrary = { [weak unfollows] urls, _ in guard let account = ultraAccounts.ultraOnlyAccount?.email else { return }; urls.forEach { unfollows?.record(feedUrl: $0, account: account) } }",
            "let unfollows = UltraUnfollowOutbox( defaults: launchDefaults, account: { [weak ultra] in ultra?.account }, isEnabled: { [weak ultra] in ultra?.isEnabled ?? false })",
            "_ultraUnfollowOutbox = State(initialValue: unfollows)",
            "@State private var ultraUnfollowOutbox: UltraUnfollowOutbox",
            "podcast.afterSyncPass = { [weak ultraAfterSyncPass] in await ultraAfterSyncPass?.run() }",
            "_ultraAfterSyncPass = State(initialValue: ultraAfterSyncPass)",
            "@State private var ultraAfterSyncPass: UltraAfterSyncPass",
        ]
        for row in rows {
            XCTAssertEqual(flat.components(separatedBy: row).count - 1, 1, "YourPodsApp must contain exactly once: \(row)")
        }
        // The rig the orchestrator tests drive wires the same hook, word for word.
        let rig = flattened(try source("YourPodsTests/UltraAfterSyncPassTests.swift"))
        let hook = "{ [weak unfollows] urls, _ in guard let account = ultraAccounts.ultraOnlyAccount?.email else { return }; urls.forEach { unfollows?.record(feedUrl: $0, account: account) } }"
        XCTAssertEqual(rig.components(separatedBy: "let app: @MainActor ([String], PodcastManager.SubscriptionRemovalCause) -> Void = " + hook).count - 1, 1,
                       "UltraAfterSyncRig.observeRemovals must replicate the app's removal hook exactly")
        let libraryKeys = "{ [weak podcast] in guard let podcast, podcast.activeProfileId != nil else { return nil }; return Set(podcast.activeProfileSubscriptionUrls.compactMap(UltraFeedKey.key)) }"
        XCTAssertEqual(rig.components(separatedBy: "inputs.libraryKeys = " + libraryKeys).count - 1, 1,
                       "UltraAfterSyncRig.readsTheLibrary must read the library exactly as the app does")
    }
}

// MARK: - The Ultra server, as a URLProtocol

/// Stands in for the YourPods server's Ultra routes. A request is recorded by name (`clipPlayed`, `submitVote`, `unfollow` for a
/// `DELETE /ultra/follows`, else its path),
/// may fire a hook on the URL loading thread before it is answered, and is answered as scripted: a success by default.
/// A 200 for a vote does not decode as one, which the outbox settles as an unreadable answer: the entry leaves either way.
final class UltraPassURLProtocol: URLProtocol {
    enum Answer: Sendable {
        case ok
        case rateLimited(retryAfter: Int)
        case offline
        case unauthorized
    }

    private struct State: Sendable {
        var calls: [String] = []
        var onRequest: (@Sendable (String) -> Void)?
        var answers: [String: Answer] = [:]
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// The names of the requests that reached the server, in order.
    static var calls: [String] { state.withLock { $0.calls } }
    static func reset() { state.withLock { $0 = State() } }
    /// Fires on the URL loading thread, before the request is answered.
    static func setOnRequest(_ hook: (@Sendable (String) -> Void)?) { state.withLock { $0.onRequest = hook } }
    static func script(_ call: String, _ answer: Answer) { state.withLock { $0.answers[call] = answer } }

    private static func name(method: String, path: String) -> String {
        switch (method, path) {
        case (_, "/api/yourpods/ultra/clips/played"): return "clipPlayed"
        case (_, "/api/yourpods/ultra/feedback"): return "submitVote"
        case ("DELETE", "/api/yourpods/ultra/follows"): return "unfollow"
        default: return path
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let name = Self.name(method: request.httpMethod ?? "GET", path: request.url?.path ?? "")
        let (hook, answer) = Self.state.withLock { state -> ((@Sendable (String) -> Void)?, Answer) in
            state.calls.append(name)
            return (state.onRequest, state.answers[name] ?? .ok)
        }
        hook?(name)
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        switch answer {
        case .offline:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case .rateLimited(let seconds):
            respond(url, status: 429, headers: ["Retry-After": String(seconds)], body: Data("slow down".utf8))
        case .unauthorized:
            respond(url, status: 401, headers: [:], body: Data())
        case .ok:
            let body = name == "clipPlayed" ? Data() : Data((name == "unfollow" ? #"{"removed":true}"# : "{}").utf8)
            respond(url, status: name == "clipPlayed" ? 204 : 200, headers: [:], body: body)
        }
    }

    private func respond(_ url: URL, status: Int, headers: [String: String], body: Data) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - An Ultra-only world and the real pass over it

/// A count of how often the pass asked for each outbox, kept apart from the rig so its closures need no `self` in `init`.
@MainActor
final class UltraAfterSyncReads {
    var played = 0
    var votes = 0
    var unfollows = 0
}

/// What the pass reads of the Ultra store and the library for its unfollow drain, set by a test: the follows list (nil: not loaded)
/// and this device's library keys.
@MainActor
final class UltraAfterSyncInputs {
    var follows: [UltraFollow]?
    /// Nil: there is no active profile, so this device's library is not known.
    var libraryKeys: () -> Set<String>? = { [] }
    /// How often the pass called `onUnfollowed`.
    var unfollowedSignals = 0
}

/// An Ultra-only world as plain values behind a resolver whose client is built over `protocolClass`, with owed marks and votes in
/// real outboxes, and the real `UltraAfterSyncPass` over all of it. The stored mode sits behind a lock, so a hook on the URL
/// loading thread can clear it while the pass is mid-drain.
@MainActor
final class UltraAfterSyncRig {
    /// The Ultra account's email (`UltraOnlyWireWorld.yourPods`'s username, lowercased).
    static let email = UltraOnlyWireWorld.email
    private static let moments = ["ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11", "ultra-topic:11111111-1111-4111-8111-111111111111"]

    private let modeBox: OSAllocatedUnfairLock<String?>
    private let outboxAccountBox = OSAllocatedUnfairLock<String?>(initialState: UltraAfterSyncRig.email)
    let resolver: UltraAccountResolver
    let played: UltraPlayedOutbox
    let votes: UltraVoteOutbox
    let unfollows: UltraUnfollowOutbox
    /// The defaults the unfollow outbox keeps its lists in, which remembers every write.
    let unfollowDefaults: UltraRecordingDefaults
    let pass: UltraAfterSyncPass
    /// The follows list and library keys the pass's unfollow drain reads, and its signal count.
    let inputs = UltraAfterSyncInputs()
    /// How often the pass asked for each outbox. The outboxes stop themselves on cancellation, so this is what shows the pass's own
    /// checks: it asks for an outbox only when it goes on to drain it.
    let reads = UltraAfterSyncReads()

    /// - Parameters:
    ///   - active: the active sync profile (nil: none). The saved YourPods profile (`UltraOnlyWireWorld.yourPods`) is always saved.
    ///   - mode: the stored Ultra-only mode, a profile id or nil.
    ///   - marks: how many done marks are owed (at most two), filed under the Ultra account.
    ///   - votes: how many ratings are owed (at most one).
    ///   - followsMode: whether the outboxes' account is the resolver's, and so goes away with the mode. Otherwise it is the Ultra
    ///     account's email until `setOutboxAccount` says otherwise, as the app wires `UltraStore.account`.
    ///   - extraSaved: further saved profiles, such as a second YourPods account the mode can switch to. Firebase is signed in as
    ///     whichever saved YourPods profile the stored mode names.
    ///   - unfollowsOwed: feed URLs whose removal is recorded in the unfollow outbox under the Ultra account, now.
    ///   - protocolClass: the server the Ultra-only client talks to.
    ///   - sleep: the pass's budget timer (`UltraBudgetTimer.sleep`); nil is a real `Task.sleep`, as in the app, which a pass that
    ///     ends before its budget cancels.
    ///   - authProvider: where the client's token comes from; nil is `StubAuthProvider`, which answers at once. `UltraTokenGate` holds it.
    init(test: XCTestCase, active: ServerProfile?, mode: String?, marks: Int, votes ratings: Int, followsMode: Bool = false,
         extraSaved: [ServerProfile] = [], unfollowsOwed: [String] = [],
         protocolClass: URLProtocol.Type = UltraPassURLProtocol.self,
         authProvider: (any AuthProvider)? = nil,
         sleep: (@Sendable (Duration) async throws -> Void)? = nil) throws {
        let yourPods = UltraOnlyWireWorld.yourPods
        let saved = ([active, yourPods].compactMap { $0 } + extraSaved).reduce(into: [ServerProfile]()) { list, profile in
            if !list.contains(where: { $0.id == profile.id }) { list.append(profile) }
        }
        let modeBox = OSAllocatedUnfairLock<String?>(initialState: mode)
        self.modeBox = modeBox
        let email = Self.email
        func makeClient(_ profile: ServerProfile) -> YourPodsProClient {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [protocolClass]
            return YourPodsProClient(baseUrl: profile.baseUrl ?? "", authProvider: authProvider ?? StubAuthProvider(),
                                     session: URLSession(configuration: config))
        }
        // A YourPods profile that syncs has its client wired on the sync entry point, as the app wires it: the resolver then hands out
        // that very client, which is what the pass must never drain through (`ProSyncOrchestrator` drains there).
        let wired: YourPodsProClient? = active.flatMap { $0.profileType == .yourpodsPro ? makeClient($0) : nil }
        let resolver = UltraAccountResolver(dependencies: UltraAccountResolver.Dependencies(
            activeProfile: { active },
            savedProfiles: { saved },
            ultraOnlyProfileID: { modeBox.withLock { $0 } },
            setUltraOnlyProfileID: { value in modeBox.withLock { $0 = value } },
            wiredClient: { wired },
            signedInEmail: { modeBox.withLock { $0 }.flatMap { id in saved.first { $0.id == id }?.username?.lowercased() } ?? email },
            isAccountLocked: { _ in false },
            makeClient: { makeClient($0) }))
        self.resolver = resolver
        let outboxAccountBox = outboxAccountBox
        let account: () -> String? = followsMode ? { [unowned resolver] in resolver.accountKey } : { outboxAccountBox.withLock { $0 } }
        played = try UltraDoneMarkTestSupport.makeOutbox(test, pending: Array(Self.moments.prefix(marks)), liveAccount: account)
        votes = try UltraVoteTestSupport.makeOutbox(test, pending: ratings > 0 ? [.summary] : [], liveAccount: account)
        let suite = "UltraAfterSyncRig.unfollows.\(UUID().uuidString)"
        let unfollowDefaults = try XCTUnwrap(UltraRecordingDefaults(suiteName: suite))
        test.addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        self.unfollowDefaults = unfollowDefaults
        unfollows = UltraUnfollowOutbox(defaults: unfollowDefaults, account: account, isEnabled: { true })
        for feed in unfollowsOwed { unfollows.record(feedUrl: feed, account: email) }
        let playedOutbox = played
        let voteOutbox = votes
        let unfollowOutbox = unfollows
        let reads = reads
        let inputs = inputs
        pass = UltraAfterSyncPass(accounts: resolver,
                                  playedOutbox: { reads.played += 1; return playedOutbox },
                                  voteOutbox: { reads.votes += 1; return voteOutbox },
                                  unfollowOutbox: { reads.unfollows += 1; return unfollowOutbox },
                                  follows: { inputs.follows },
                                  libraryKeys: { inputs.libraryKeys() },
                                  sleep: sleep ?? { try await Task.sleep(for: $0) })
        pass.onUnfollowed = { inputs.unfollowedSignals += 1 }
    }

    /// Points the pass's library keys at `manager`'s library, as `YourPodsApp.init` does (the closure is the app's, word for word, and
    /// `test_theApp_wiresThePass_andHoldsIt` pins that).
    func readsTheLibrary(of podcast: PodcastManager) {
        inputs.libraryKeys = { [weak podcast] in guard let podcast, podcast.activeProfileId != nil else { return nil }; return Set(podcast.activeProfileSubscriptionUrls.compactMap(UltraFeedKey.key)) }
    }

    /// Wires `manager`'s removal hook as `YourPodsApp.init` wires it (the closure below is the app's, word for word, over this rig's
    /// resolver and unfollow outbox), and also tells `also` of every call, so a test can see the hook fired whatever was recorded.
    func observeRemovals(on manager: PodcastManager, also: (@MainActor ([String]) -> Void)? = nil) {
        let ultraAccounts = resolver
        let unfollows = self.unfollows
        let app: @MainActor ([String], PodcastManager.SubscriptionRemovalCause) -> Void = { [weak unfollows] urls, _ in guard let account = ultraAccounts.ultraOnlyAccount?.email else { return }; urls.forEach { unfollows?.record(feedUrl: $0, account: account) } }
        manager.onSubscriptionsLeftLibrary = { urls, cause in
            also?(urls)
            app(urls, cause)
        }
    }

    /// Clears the stored mode. Safe from any thread.
    var clearMode: @Sendable () -> Void {
        let box = modeBox
        return { box.withLock { $0 = nil } }
    }

    func setMode(_ id: String?) { modeBox.withLock { $0 = id } }

    /// Points the outboxes at `account`, as the store does when it hears of an account change. Safe from any thread.
    var setOutboxAccount: @Sendable (String?) -> Void {
        let box = outboxAccountBox
        return { account in box.withLock { $0 = account } }
    }

    /// Points the stored mode at the profile `id`. Safe from any thread.
    var switchMode: @Sendable (String?) -> Void {
        let box = modeBox
        return { id in box.withLock { $0 = id } }
    }

    /// Leaves a rating owed under `account`, whatever account the outboxes read now.
    func oweVote(_ kind: UltraRatingKind, under account: String) {
        let before = outboxAccountBox.withLock { $0 }
        outboxAccountBox.withLock { $0 = account }
        votes.book.chooseUp(on: UltraVoteTestSupport.target(kind), shownLanguage: nil)
        outboxAccountBox.withLock { $0 = before }
    }

    /// The done marks owed to the outbox's current account, and the ratings owed to the Ultra account.
    var owedMarks: Int { played.pending.count }
    var owedVotes: Int { owedVotes(under: Self.email) }
    func owedVotes(under account: String) -> Int { votes.book.pendingVotes(account: account).count }
}

// MARK: - A real sync

/// A real `PodcastManager` over an in-memory store, built the way the orchestrator tests build one: `active` is the active sync
/// profile, saved in the standard defaults where the orchestrator factory reads it (nil: none, so Vault), and `client` is wired as
/// the sync client (nil: Vault). The library is empty, so a sync reaches no feed. What it writes to the standard defaults is
/// removed at the test's teardown.
@MainActor
final class UltraSyncHarness {
    private let container: ModelContainer
    let manager: PodcastManager
    let player: PlayerManager
    let settings: SettingsManager
    let downloads: DownloadManager
    private let audio: AudioManager

    var context: ModelContext { container.mainContext }

    init(test: XCTestCase, active: ServerProfile?, client: (any SyncClient)?, feedFetcher: FeedFetching = RSSService()) async throws {
        let id = active?.id ?? "none"
        let keys = ["serverProfiles", "activeProfileId", "episodeActionMap", "savedQueue", "savedCurrentItem", "savedCurrentPosition",
                    "subscriptionUrls_\(id)", "lastSubscriptionSync_\(id)", "lastEpisodeActionSync_\(id)",
                    "pendingSubscriptionAdds_\(id)", "pendingSubscriptionRemovals_\(id)", "pendingSubscriptionFetches_\(id)",
                    "pendingFavoritePushes_\(id)", "pendingFavoritePushes_global", "pendingHiddenPushes_\(id)", "pendingHiddenPushes_global",
                    "autoHideUnplayedEnabled", "autoHideUnplayedDays", "hiddenEpisodeGuids", "autoHideLog"]
        test.addTeardownBlock { for key in keys { UserDefaults.standard.removeObject(forKey: key) } }
        let defaults = UserDefaults.standard
        if let active {
            defaults.set(try JSONEncoder().encode([active]), forKey: "serverProfiles")
            defaults.set(active.id, forKey: "activeProfileId")
        } else {
            defaults.removeObject(forKey: "serverProfiles")
            defaults.removeObject(forKey: "activeProfileId")
        }
        container = try ModelContainer(for: Podcast.self, Episode.self, Annotation.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        manager = PodcastManager(modelContext: container.mainContext, feedFetcher: feedFetcher)
        // `loadActionMap()` migrates a seeded defaults blob into a profile-scoped file, which clearing defaults alone leaves behind.
        let manager = manager
        test.addTeardownBlock { @MainActor in manager.clearProfileData(profileId: id) }
        audio = AudioManager()
        try await audio.awaitQueueRestoration()
        player = PlayerManager(audioManager: audio)
        player.podcastManager = manager
        settings = SettingsManager.withTestAccounts()
        downloads = DownloadManager()
        manager.downloadManager = downloads
        manager.settingsManager = settings
        if let client {
            manager.setSyncClient(client, deviceId: "test-device")
            player.setSyncClient(client, deviceId: "test-device")
            player.cancelInFlightPlaybackSync()   // the login sync is not the sync under test
            await player.playbackSyncTask?.value
        }
    }

    /// One public `refreshAndSync`, reporting its outcome.
    func sync() async -> PodcastManager.SyncRunOutcome {
        await manager.refreshAndSyncReportingOutcome(playerManager: player, downloadManager: downloads, settingsManager: settings,
                                                     strategy: .serverWins)
    }
}

/// Answers "nothing changed" for every feed, so a sync's feed refresh runs its real control flow without a network.
private struct UltraPassSilentFetcher: FeedFetching {
    func fetchFeed(url: String, authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? { nil }
}

// MARK: - A server that never answers, and the pass's budget timer

/// An Ultra server that takes every request and never answers it: a request ends only when its task is cancelled, or when
/// `failEverything()` fails it (and every later one) as offline. Requests are recorded by name as `UltraPassURLProtocol` records them.
final class UltraHeldURLProtocol: URLProtocol {
    private static let lock = NSLock()
    // Concurrency-safety: every access holds `lock`.
    nonisolated(unsafe) private static var held: [UltraHeldURLProtocol] = []
    nonisolated(unsafe) private static var recorded: [String] = []
    nonisolated(unsafe) private static var offline = false
    nonisolated(unsafe) private static var onRequest: (@Sendable (String) -> Void)?

    /// The names of the requests that reached the server, in order.
    static var calls: [String] { lock.withLock { recorded } }

    static func reset() {
        lock.withLock {
            held = []
            recorded = []
            offline = false
            onRequest = nil
        }
    }

    /// Fires on the URL loading thread once a request is held.
    static func setOnRequest(_ hook: (@Sendable (String) -> Void)?) { lock.withLock { onRequest = hook } }

    /// Fails every held request as offline, and every later one at once.
    static func failEverything() {
        let waiting: [UltraHeldURLProtocol] = lock.withLock {
            offline = true
            defer { held = [] }
            return held
        }
        for request in waiting { request.failOffline() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let name: String
        switch (method, path) {
        case (_, "/api/yourpods/ultra/clips/played"): name = "clipPlayed"
        case (_, "/api/yourpods/ultra/feedback"): name = "submitVote"
        case ("DELETE", "/api/yourpods/ultra/follows"): name = "unfollow"
        default: name = path
        }
        let (failNow, hook): (Bool, (@Sendable (String) -> Void)?) = Self.lock.withLock {
            Self.recorded.append(name)
            if Self.offline { return (true, nil) }
            Self.held.append(self)
            return (false, Self.onRequest)
        }
        if failNow { failOffline() } else { hook?(name) }
    }

    override func stopLoading() {
        Self.lock.withLock { Self.held.removeAll { $0 === self } }
    }

    private func failOffline() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
}

/// The after-sync pass's budget timer under test (`UltraAfterSyncPass`'s `sleep`): records each duration asked for, returns once
/// `expire()` has been called, and throws `CancellationError` when its task is cancelled first, as `Task.sleep` does. No real time
/// passes.
final class UltraBudgetTimer: Sendable {
    private struct State: Sendable {
        var asked: [Duration] = []
        var expired = false
        var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
        var onAsked: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Every duration the pass asked to sleep for, in order.
    var asked: [Duration] { state.withLock { $0.asked } }

    /// Called each time the pass asks for a sleep.
    var onAsked: (@Sendable () -> Void)? {
        get { state.withLock { $0.onAsked } }
        set { state.withLock { $0.onAsked = newValue } }
    }

    /// The budget is spent: every sleep returns, now and later.
    func expire() {
        let waiting = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
            state.expired = true
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiting { waiter.resume() }
    }

    func sleep(_ duration: Duration) async throws {
        let notify = state.withLock { state -> (@Sendable () -> Void)? in
            state.asked.append(duration)
            return state.onAsked
        }
        notify?()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Now { case wait, expired, cancelled }
                let now: Now = state.withLock { state in
                    if state.expired { return .expired }
                    if Task.isCancelled { return .cancelled }
                    state.waiters[id] = continuation
                    return .wait
                }
                switch now {
                case .wait: break
                case .expired: continuation.resume()
                case .cancelled: continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

/// An `AuthProvider` whose token fetch holds every caller until `release()`, and ignores cancellation while it does: the shape of
/// a Firebase `getIDToken` refresh in flight, which cannot be cancelled. Counts the fetches that arrived. After `release()` every
/// fetch answers at once. With `holdsOnlyForcedRefreshes` only the refresh the client asks for after a 401 is held; an ordinary
/// fetch answers at once and is not counted.
final class UltraTokenGate: AuthProvider {
    private struct State: Sendable {
        var arrivals = 0
        var released = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        var onArrival: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let holdsOnlyForcedRefreshes: Bool

    init(holdsOnlyForcedRefreshes: Bool = false) {
        self.holdsOnlyForcedRefreshes = holdsOnlyForcedRefreshes
    }

    /// How many token fetches have arrived (held ones only, with `holdsOnlyForcedRefreshes`).
    var arrivals: Int { state.withLock { $0.arrivals } }

    /// Called when the first fetch arrives, once (so it can fulfil an expectation).
    var onArrival: (@Sendable () -> Void)? {
        get { state.withLock { $0.onArrival } }
        set { state.withLock { $0.onArrival = newValue } }
    }

    /// Lets every held fetch, and every later one, return its token.
    func release() {
        let waiting = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.released = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiting { waiter.resume() }
    }

    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { "test@example.com" }
    func signIn(email: String, password: String) async throws -> String { "stub-token" }
    func createUser(email: String, password: String) async throws -> String { "stub-token" }
    func signOut() async {}

    func getValidToken() async throws -> String {
        try await getValidToken(forcingRefresh: false)
    }

    func getValidToken(forcingRefresh: Bool) async throws -> String {
        if holdsOnlyForcedRefreshes, !forcingRefresh { return "stub-token" }
        let notify = state.withLock { state -> (@Sendable () -> Void)? in
            state.arrivals += 1
            defer { state.onArrival = nil }
            return state.onArrival
        }
        notify?()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let releasedAlready = state.withLock { state -> Bool in
                if state.released { return true }
                state.waiters.append(continuation)
                return false
            }
            if releasedAlready { continuation.resume() }
        }
        return "stub-token"
    }
}

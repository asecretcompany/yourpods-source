import XCTest
@testable import YourPods

/// The drain of owed Ultra votes: what is
/// sent, in what order, what each answer or failure does to the vote, and when nothing is sent at all.
///
/// A fake `UltraVoteAPI` actor over an isolated defaults suite and injected `account`, `now` and `isEnabled` closures: no
/// network, no sleeping.
@MainActor
final class UltraVoteOutboxTests: XCTestCase {

    // MARK: Fixtures and harness

    /// What the outbox sees of the world: who is signed in, what time it is, whether Ultra is on. Main-actor isolation lets the
    /// fake's `@MainActor @Sendable` hook capture it.
    @MainActor
    private final class World {
        static let start = Date(timeIntervalSince1970: 1_791_241_262)
        var account: String? = UltraVoteTestSupport.account
        var now = World.start
        var enabled = true
    }

    private func make(_ world: World) throws -> UltraVoteOutbox {
        let name = "UltraVoteOutboxTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let book = UltraVoteBook(defaults: defaults, account: { world.account }, now: { world.now }, locale: { "en" })
        return UltraVoteOutbox(book: book, now: { world.now }, isEnabled: { world.enabled })
    }

    private actor FakeVoteAPI: UltraVoteAPI {
        private(set) var sent: [UltraVote] = []
        private var answers: [Result<UltraFeedbackVote, Error>] = []
        private var duringSend: (@MainActor @Sendable () -> Void)?
        func script(_ answers: [Result<UltraFeedbackVote, Error>]) { self.answers = answers }
        func setDuringSend(_ hook: (@MainActor @Sendable () -> Void)?) { duringSend = hook }
        /// Unscripted, the server stored what was sent and answers it back.
        func submitVote(_ vote: UltraVote) async throws -> UltraFeedbackVote {
            sent.append(vote)
            if let hook = duringSend { duringSend = nil; await hook() }
            guard !answers.isEmpty else {
                return UltraFeedbackVote(kind: vote.target.kind, rating: vote.rating, comment: vote.comment, clientUpdatedAt: vote.updatedAt)
            }
            return try answers.removeFirst().get()
        }
    }

    // MARK: - What is sent, and what an answer does

    func test_drain_sendsEveryPendingVote_oldestFirst_andAdoptsEachAnswerAsIs() async throws {
        let world = World()
        let outbox = try make(world)
        let summary = UltraVoteTestSupport.target(.summary)
        let moments = UltraVoteTestSupport.target(.moments)
        outbox.book.chooseUp(on: summary, shownLanguage: nil)
        world.now = World.start.addingTimeInterval(5)
        outbox.book.cast(.down, comment: "Wrong", on: moments, shownLanguage: nil)
        let api = FakeVoteAPI()
        await api.script([.success(UltraFeedbackVote(kind: .summary, rating: .down, comment: "From the web",
                                                     clientUpdatedAt: World.start.addingTimeInterval(60)))])

        await outbox.drain(using: api)

        let sent = await api.sent
        XCTAssertEqual(sent.map(\.target.kind), [.summary, .moments])
        XCTAssertEqual(outbox.book.vote(for: summary),
                       UltraVote(target: summary, rating: .down, comment: "From the web", locale: "en", shownLanguage: nil,
                                 updatedAt: World.start.addingTimeInterval(60), pending: false))
        XCTAssertEqual(outbox.book.rating(for: moments), .down)
        XCTAssertEqual(outbox.book.vote(for: moments)?.pending, false)
        XCTAssertEqual(outbox.book.pendingVotes(account: UltraVoteTestSupport.account), [])
    }

    /// A second tap made while the first is on the wire wins on screen and on the server.
    func test_drain_aWriteMadeDuringTheSend_staysPending_andGoesOutInTheSameDrain() async throws {
        let world = World()
        let outbox = try make(world)
        let summary = UltraVoteTestSupport.target(.summary)
        outbox.book.chooseUp(on: summary, shownLanguage: nil)
        let api = FakeVoteAPI()
        let book = outbox.book
        await api.setDuringSend { book.cast(.down, comment: "Wrong", on: summary, shownLanguage: nil) }

        await outbox.drain(using: api)

        let sent = await api.sent
        XCTAssertEqual(sent.map(\.rating), [.up, .down])
        XCTAssertEqual(outbox.book.rating(for: summary), .down)
        XCTAssertEqual(outbox.book.vote(for: summary)?.pending, false)
    }

    // MARK: - Which failures drop a vote

    func test_failure_table() {
        let rows: [(error: any Error, expected: UltraVoteFailure)] = [
            (UltraRefusal(status: 400, reason: "feedback_invalid"), .drop(.refused)), (UltraRefusal(status: 400, reason: "comment_too_long"), .drop(.refused)),
            (UltraRefusal(status: 403, reason: "ratings_closed"), .drop(.closed)), (UltraRefusal(status: 404, reason: "not_unlocked"), .drop(.refused)),
            (UltraRefusal(status: 409, reason: "stale_generation"), .drop(.stale)), (UltraRefusal(status: 502, reason: "feed_unreachable"), .retry(afterSec: nil)),
            (YourPodsProError.httpError(400), .drop(.refused)), (YourPodsProError.forbidden, .drop(.refused)),
            (YourPodsProError.accountLocked, .drop(.refused)), (YourPodsProError.subscriptionRequired(nil), .drop(.refused)),
            (YourPodsProError.ultraRequired(PaymentRequiredInfo(action: nil, accountTier: nil, requiredTier: "ultra", upgradeUrl: nil, allowedEndpoints: nil, reason: nil, balance: nil, needed: nil, refillAt: nil)), .drop(.refused)),
            (YourPodsProError.conflict, .drop(.stale)), (YourPodsProError.conflictStale, .drop(.stale)),
            (YourPodsProError.httpError(408), .retry(afterSec: nil)), (YourPodsProError.unauthorized, .retry(afterSec: nil)),
            (YourPodsProError.rateLimited(retryAfterSec: 30), .retry(afterSec: 30)), (YourPodsProError.serverError(503), .retry(afterSec: nil)),
            (YourPodsProError.connectionFailed(host: "api.yourpods.app", reason: "offline"), .retry(afterSec: nil)),
            (YourPodsProError.requestCancelled, .retry(afterSec: nil)), (YourPodsProError.invalidResponse, .retry(afterSec: nil)),
            (DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "unreadable 200")), .drop(.unreadable)),
            (URLError(.notConnectedToInternet), .retry(afterSec: nil)),
        ]
        for row in rows {
            XCTAssertEqual(UltraVoteOutbox.failure(of: row.error), row.expected, "\(row.error)")
        }
    }

    func test_drain_aRefusalDropsTheVoteSilently_andGoesOn_aRetryableFailureKeepsItAndStops_table() async throws {
        let rows: [(error: any Error, sends: Int, owed: [UltraRatingKind])] = [
            (UltraRefusal(status: 400, reason: "feedback_invalid"), 2, []),
            (YourPodsProError.connectionFailed(host: "h", reason: "r"), 1, [.summary, .moments]),
        ]
        for row in rows {
            let world = World()
            let outbox = try make(world)
            let summary = UltraVoteTestSupport.target(.summary)
            outbox.book.chooseUp(on: summary, shownLanguage: nil)
            outbox.book.chooseUp(on: UltraVoteTestSupport.target(.moments), shownLanguage: nil)
            let api = FakeVoteAPI()
            await api.script([.failure(row.error)])

            await outbox.drain(using: api)

            let sent = await api.sent
            XCTAssertEqual(sent.count, row.sends, "\(row.error)")
            XCTAssertEqual(outbox.book.pendingVotes(account: UltraVoteTestSupport.account).map(\.target.kind), row.owed, "\(row.error)")
            if row.owed.isEmpty {
                XCTAssertEqual(outbox.book.rating(for: summary), .up, "refused, but shown as the listener left it")
                XCTAssertEqual(outbox.book.vote(for: summary)?.pending, false, "\(row.error)")
            }
        }
    }

    /// Votes owed when the episode was reprocessed or ratings closed are dropped without a word and without a
    /// retry loop; the app is told, to re-read that episode (409) or to hide the thumbs (403).
    func test_drain_a409AsksForAReRead_andA403RatingsClosedHidesTheThumbs() async throws {
        let world = World()
        let outbox = try make(world)
        let summary = UltraVoteTestSupport.target(.summary)
        outbox.book.chooseUp(on: summary, shownLanguage: nil)
        outbox.book.chooseUp(on: UltraVoteTestSupport.target(.moments), shownLanguage: nil)
        var staleTargets: [UltraVoteTarget] = []
        var closedCount = 0
        outbox.onStale = { staleTargets.append($0) }
        outbox.onClosed = { closedCount += 1 }
        let api = FakeVoteAPI()
        await api.script([.failure(UltraRefusal(status: 409, reason: "stale_generation")),
                          .failure(UltraRefusal(status: 403, reason: "ratings_closed"))])

        await outbox.drain(using: api)

        XCTAssertEqual(staleTargets, [summary])
        XCTAssertEqual(closedCount, 1)
        XCTAssertEqual(outbox.book.pendingVotes(account: UltraVoteTestSupport.account), [])
    }

    /// A 429 is the household's bucket, so the outbox holds its own drains until `Retry-After` has passed.
    func test_drain_after429_sendsNothingUntilTheWaitHasPassed() async throws {
        let world = World()
        let outbox = try make(world)
        outbox.book.chooseUp(on: UltraVoteTestSupport.target(.summary), shownLanguage: nil)
        let api = FakeVoteAPI()
        await api.script([.failure(YourPodsProError.rateLimited(retryAfterSec: 30))])

        await outbox.drain(using: api)
        var sent = await api.sent
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(outbox.book.pendingVotes(account: UltraVoteTestSupport.account).count, 1)

        world.now = World.start.addingTimeInterval(29)
        await outbox.drain(using: api)
        sent = await api.sent
        XCTAssertEqual(sent.count, 1, "29 s into a 30 s wait")

        world.now = World.start.addingTimeInterval(30)
        await outbox.drain(using: api)
        sent = await api.sent
        XCTAssertEqual(sent.count, 2, "the wait has passed")
        XCTAssertEqual(outbox.book.pendingVotes(account: UltraVoteTestSupport.account), [])
    }

    // MARK: - When nothing is sent

    func test_drain_sendsNothing_withoutAClient_whileUltraIsOff_forAnotherAccount_orWithNone_table() async throws {
        enum Row: CaseIterable { case noClient, ultraOff, anotherAccount, noAccount }
        for row in Row.allCases {
            let world = World()
            let outbox = try make(world)
            outbox.book.chooseUp(on: UltraVoteTestSupport.target(.summary), shownLanguage: nil)
            let api = FakeVoteAPI()

            switch row {
            case .noClient:
                await outbox.drain(using: nil)
            case .ultraOff:
                world.enabled = false
                await outbox.drain(using: api)
            case .anotherAccount:
                await outbox.drain(using: api, boundTo: "someone.else@example.com")
            case .noAccount:
                world.account = nil
                await outbox.drain(using: api)
            }

            let sent = await api.sent
            XCTAssertEqual(sent, [], "\(row)")
            XCTAssertEqual(outbox.book.pendingVotes(account: UltraVoteTestSupport.account).count, 1, "\(row)")
        }
    }

    func test_drain_stopsWhenTheAccountChangesBetweenSends() async throws {
        let world = World()
        let outbox = try make(world)
        let summary = UltraVoteTestSupport.target(.summary)
        outbox.book.chooseUp(on: summary, shownLanguage: nil)
        outbox.book.chooseUp(on: UltraVoteTestSupport.target(.moments), shownLanguage: nil)
        let api = FakeVoteAPI()
        await api.setDuringSend { world.account = "someone.else@example.com" }

        await outbox.drain(using: api, boundTo: UltraVoteTestSupport.account)

        let sent = await api.sent
        XCTAssertEqual(sent.count, 1)
        // `vote(for:)` reads the live account, which the hook has switched: read back under the account the vote was sent for.
        world.account = UltraVoteTestSupport.account
        XCTAssertEqual(outbox.book.vote(for: summary)?.pending, false, "the answer is filed under the account it was sent for")
        XCTAssertEqual(outbox.book.pendingVotes(account: UltraVoteTestSupport.account).map(\.target.kind), [.moments])
    }
}

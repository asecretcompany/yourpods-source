import XCTest
@testable import YourPods

/// `UltraOfferModel`: the offer is fetched at most once a minute per account and kept through a
/// failed fetch; a purchase waits for `/auth/session` on the exact delays and never offers Buy again while it is confirming; one
/// purchase and one restore run at a time; a restore is not a purchase; each account's state is kept for the launch and shown only
/// while that account is active; and the model never turns Ultra on by itself.
@MainActor
final class UltraOfferModelTests: XCTestCase {

    // MARK: - Fakes

    // Concurrency-safety: test-only; every field is guarded by `lock`.
    private final class FakeOfferAPI: UltraAccountAPI, @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [Result<AccountUltraOffer, Error>]
        private var calls = 0
        private var hook: (@Sendable (Int) async -> Void)?
        /// Answers in order; the last one repeats.
        init(_ answers: [Result<AccountUltraOffer, Error>]) { self.answers = answers }
        var fetches: Int { lock.withLock { calls } }
        /// Every fetch from now on answers these, in order; the last one repeats.
        func answer(_ next: [Result<AccountUltraOffer, Error>]) { lock.withLock { answers = next } }
        /// Runs inside each fetch, with how many have been made (this one included), before it answers.
        func onFetch(_ hook: @escaping @Sendable (Int) async -> Void) { lock.withLock { self.hook = hook } }
        func accountUltra() async throws -> AccountUltraOffer {
            let (hook, count) = lock.withLock { () -> ((@Sendable (Int) async -> Void)?, Int) in
                calls += 1
                return (hook, calls)
            }
            await hook?(count)
            return try lock.withLock {
                try (answers.count > 1 ? answers.removeFirst() : answers[0]).get()
            }
        }
    }

    // Concurrency-safety: test-only; every field is guarded by `lock`.
    private final class FakeSessionAPI: YourPodsAccountAPI, @unchecked Sendable {
        private let lock = NSLock()
        private var sessions: [ProSessionResponse]
        private var calls = 0
        private var failure: Error?
        private var hook: (@Sendable (Int) async -> Void)?
        /// Answers in order; the last one repeats.
        init(_ sessions: [ProSessionResponse]) { self.sessions = sessions }
        var checks: Int { lock.withLock { calls } }
        /// Every check from now on answers these, in order; the last one repeats.
        func answer(_ next: [ProSessionResponse]) { lock.withLock { sessions = next } }
        /// Every check from now on throws `error`.
        func fail(with error: Error) { lock.withLock { failure = error } }
        /// Runs inside each check, with how many have been made (this one included), before it answers.
        func onValidate(_ hook: @escaping @Sendable (Int) async -> Void) { lock.withLock { self.hook = hook } }
        func validateSession() async throws -> ProSessionResponse {
            let (hook, count) = lock.withLock { () -> ((@Sendable (Int) async -> Void)?, Int) in
                calls += 1
                return (hook, calls)
            }
            await hook?(count)
            return try lock.withLock {
                if let failure { throw failure }
                return sessions.count > 1 ? sessions.removeFirst() : sessions[0]
            }
        }
        func submitSyncUnlockProof(_ proof: SyncUnlockProof) async throws -> SyncUnlockProofResult { .tier("sync") }
    }

    /// Records every delay it is asked to sleep and returns at once, then honours cancellation as `Task.sleep` does.
    // Concurrency-safety: test-only; every field is guarded by `lock`.
    private final class RecordingSleeper: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [Duration] = []
        private var cancelled: [Bool] = []
        private var hook: (@Sendable (Int) async -> Void)?
        var durations: [Duration] { lock.withLock { seen } }
        /// Whether the sleeping task had been cancelled when each sleep's hook returned.
        var cancelledAfterHook: [Bool] { lock.withLock { cancelled } }
        /// Runs inside each sleep, with how many sleeps have begun (this one included), before it returns.
        func onSleep(_ hook: @escaping @Sendable (Int) async -> Void) { lock.withLock { self.hook = hook } }
        func sleep(_ duration: Duration) async throws {
            let (hook, count) = lock.withLock { () -> ((@Sendable (Int) async -> Void)?, Int) in
                seen.append(duration)
                return (hook, seen.count)
            }
            await hook?(count)
            let isCancelled = Task.isCancelled
            lock.withLock { cancelled.append(isCancelled) }
            try Task.checkCancellation()
        }
    }

    /// A flag set from any context: a sleep's hook, or an observation's `onChange`.
    // Concurrency-safety: test-only; `flag` is guarded by `lock`.
    private final class SeenFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        var value: Bool {
            get { lock.withLock { flag } }
            set { lock.withLock { flag = newValue } }
        }
    }

    /// Holds an async call until the test opens it.
    @MainActor
    private final class Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    /// What the app's services answer, as the model reads them.
    @MainActor
    private final class World {
        var account: String? = "uid-a"
        var sessionSaysUltra = false
        /// RevenueCat's snapshot has the `ultra` entitlement: the listener has paid.
        var rcUltra = false
        /// Whether an applied session answer is what `sessionSaysUltra` reads next, as in the app. False only to prove that nothing loops
        /// when it is not.
        var applyPropagates = true
        var channel: BuildChannel = .appStore
        var storefront: String? = "USA"
        var price: String? = "$1.00"
        /// The yearly product's price; nil (the yearly product has not loaded) unless a test sets it.
        var yearlyPrice: UltraYearlyPrice?
        /// The plan each purchase was asked to buy, in order.
        var boughtPlans: [UltraPlan] = []
        var purchaseOutcome: UltraPurchaseOutcome = .purchased
        var restoreOutcome: UltraPurchaseOutcome = .purchased
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var isMac = false
        var offerAPI: FakeOfferAPI?
        var sessionAPI: FakeSessionAPI?
        /// purchase, restore, record:<account> and apply, in the order they happened.
        var events: [String] = []
        var storefrontReads = 0
        var purchases = 0
        var restores = 0
        /// Asks for RevenueCat's `ultra` offering once more, and what that does (the price loading, say).
        var retries = 0
        var onRetry: (@MainActor () -> Void)?
        /// Runs inside the purchase (or the restore), before it answers: the listener switching account, or a gate the test opens.
        var duringPurchase: (@MainActor () async -> Void)?
        var duringRestore: (@MainActor () async -> Void)?

        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
        func switchAccount(to account: String?) { self.account = account }
    }

    private var world: World!
    private var sleeper: RecordingSleeper!

    override func setUp() async throws {
        try await super.setUp()
        world = World()
        sleeper = RecordingSleeper()
    }

    override func tearDown() async throws {
        world = nil
        sleeper = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private static let renewsAt = Date(timeIntervalSince1970: 1_802_000_000)

    private static func offer(salesOpen: Bool? = true, sandboxOk: Bool? = true, proVia: String? = nil,
                              subscription: AccountUltraOffer.Subscription? = nil) -> AccountUltraOffer {
        AccountUltraOffer(appStoreSalesOpen: salesOpen, appStoreSandboxOk: sandboxOk, proVia: proVia, subscription: subscription)
    }

    /// An account that may buy on an App Store build.
    private static let salesOpen = offer()
    /// An account holding an App Store Ultra subscription.
    private static let appStorePlan = offer(subscription: .init(status: "active", renewsAt: renewsAt, cancelAtPeriodEnd: false,
                                                                via: "app_store", manageUrl: nil))
    private static let appStorePlanState = UltraOfferState.plan(place: .appStore, date: .renews(renewsAt), manage: .appleSheet)

    private static func session(ultra: Bool) throws -> ProSessionResponse {
        let json: [String: Any] = ["user": ["id": "u1", "email": "me@example.com", "firebaseUid": "uid-a"],
                                   "isPro": true, "accountTier": "pro", "earlyAdopterPricingEligible": false, "ultra": ultra]
        return try JSONDecoder().decode(ProSessionResponse.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @discardableResult
    private func offers(_ answers: [Result<AccountUltraOffer, Error>]) -> FakeOfferAPI {
        let api = FakeOfferAPI(answers)
        world.offerAPI = api
        return api
    }

    @discardableResult
    private func sessions(ultra answers: [Bool]) throws -> FakeSessionAPI {
        let api = FakeSessionAPI(try answers.map { try Self.session(ultra: $0) })
        world.sessionAPI = api
        return api
    }

    private func makeModel() -> UltraOfferModel {
        let world = self.world!
        let sleeper = self.sleeper!
        return UltraOfferModel(dependencies: .init(
            offerAPI: { world.offerAPI },
            sessionAPI: { world.sessionAPI },
            activeAccountID: { world.account },
            sessionSaysUltra: { world.sessionSaysUltra },
            rcHasUltraEntitlement: { world.rcUltra },
            channel: { world.channel },
            storefrontCountryCode: {
                world.storefrontReads += 1
                return world.storefront
            },
            ultraDisplayPrice: { world.price },
            ultraYearlyPrice: { world.yearlyPrice },
            retryOfferingIfMissing: {
                world.retries += 1
                world.onRetry?()
            },
            purchase: { plan in
                world.purchases += 1
                world.boughtPlans.append(plan)
                world.events.append("purchase")
                await world.duringPurchase?()
                return world.purchaseOutcome
            },
            restore: {
                world.restores += 1
                world.events.append("restore")
                await world.duringRestore?()
                return world.restoreOutcome
            },
            recordPurchase: { world.events.append("record:\($0)") },
            // As `SubscriptionManager.applyServerSession` does: the session's flag is what `sessionSaysUltra` reads next.
            applySession: {
                world.events.append("apply")
                if world.applyPropagates { world.sessionSaysUltra = $0.isUltra }
            },
            sleep: { try await sleeper.sleep($0) },
            now: { world.now },
            isMac: world.isMac))
    }

    // MARK: - Fetching the offer

    /// The Pro sheet asks the server at the tap whether a sandbox build may sell the active account Pro
    /// (`appStoreSandboxProOk`). The question goes out past the once-a-minute rule, so a stale answer never decides, and a failed
    /// fetch is a no even when the last answer was yes.
    func test_freshSandboxProAnswer_asksAtTheTap_andOnlyAFreshTrueSells() async {
        var allowed = Self.offer()
        allowed.appStoreSandboxProOk = true
        var refused = Self.offer()
        refused.appStoreSandboxProOk = false
        let api = offers([.success(Self.offer()), .success(refused), .success(allowed),
                          .failure(URLError(.notConnectedToInternet))])
        let model = makeModel()
        await model.settingsAppeared()
        XCTAssertEqual(api.fetches, 1, "precondition: the sheet's fetch, no Pro field")

        let rows: [(name: String, sells: Bool)] = [("refused", false), ("allowed", true), ("the fetch fails", false)]
        for (index, row) in rows.enumerated() {
            let sells = await model.freshSandboxProAnswer()
            XCTAssertEqual(sells, row.sells, row.name)
            XCTAssertEqual(api.fetches, index + 2, "\(row.name): asked within the minute anyway")
        }
    }

    func test_settingsAppeared_fetchesOncePer60s() async {
        let api = offers([.success(Self.salesOpen)])
        let model = makeModel()
        let start = world.now
        // Seconds after the first appearance, and how many fetches have been made after an appearance then.
        let rows: [(at: TimeInterval, fetches: Int)] = [(0, 1), (30, 1), (59.9, 1), (60, 2), (119, 2), (120, 3)]
        for row in rows {
            world.now = start.addingTimeInterval(row.at)
            await model.settingsAppeared()
            XCTAssertEqual(api.fetches, row.fetches, "appearing at +\(row.at) s")
        }
        XCTAssertEqual(world.storefrontReads, 3, "the storefront is read once per fetch, never per appearance")
        XCTAssertEqual(model.state, .buy)
    }

    func test_fetchFailure_keepsCachedAnswer() async {
        let rows: [(name: String, error: Error)] = [
            ("429", YourPodsProError.rateLimited(retryAfterSec: 30)),
            ("transport", YourPodsProError.connectionFailed(host: "sync.yourpods.app", reason: "offline"))
        ]
        for row in rows {
            world = World()
            let api = offers([.success(Self.salesOpen), .failure(row.error)])
            let model = makeModel()
            await model.settingsAppeared()
            XCTAssertEqual(model.state, .buy, row.name)
            world.advance(60)
            await model.settingsAppeared()
            XCTAssertEqual(api.fetches, 2, row.name)
            XCTAssertEqual(model.state, .buy, "\(row.name): a failed fetch keeps the last answer for the same account")
        }
    }

    func test_fetchFailure_withNoCache_showsNothing() async {
        let rows: [(name: String, error: Error)] = [
            ("429", YourPodsProError.rateLimited(retryAfterSec: 30)),
            ("transport", YourPodsProError.connectionFailed(host: "sync.yourpods.app", reason: "offline"))
        ]
        for row in rows {
            world = World()
            let api = offers([.failure(row.error), .success(Self.salesOpen)])
            let model = makeModel()
            await model.settingsAppeared()
            XCTAssertEqual(model.state, .nothing, "\(row.name): no server answer, no Ultra text")
            world.advance(30)
            await model.settingsAppeared()
            XCTAssertEqual(api.fetches, 1, "\(row.name): a failed fetch counts toward the minute too, so a 429 is not retried at once")
            world.advance(30)
            await model.settingsAppeared()
            XCTAssertEqual(api.fetches, 2, row.name)
            XCTAssertEqual(model.state, .buy, row.name)
        }
    }

    func test_cancelledFetch_doesNotHoldTheMinute() async {
        let rows: [(name: String, error: Error)] = [
            ("task cancelled", CancellationError()),
            ("URLSession cancelled", URLError(.cancelled)),
            ("client cancelled", YourPodsProError.requestCancelled),
        ]
        for row in rows {
            world = World()
            let api = offers([.success(Self.salesOpen), .failure(row.error), .success(Self.salesOpen)])
            let model = makeModel()
            await model.settingsAppeared()
            world.advance(60)
            await model.settingsAppeared()
            XCTAssertEqual(api.fetches, 2, row.name)
            XCTAssertEqual(model.state, .buy, "\(row.name): the last answer is kept")
            world.advance(1)
            await model.settingsAppeared()
            XCTAssertEqual(api.fetches, 3, "\(row.name): the cancelled fetch left the minute where the last real one put it")
        }
    }

    func test_offerAnswerArrivingAfterASwitch_isNotStored_andTheAccountRefetches() async {
        let api = offers([.success(Self.salesOpen)])
        let model = makeModel()
        await model.settingsAppeared()
        XCTAssertEqual(model.state, .buy)

        // A minute later A's fetch goes out; while it is in flight the listener switches to B, then the answer (a different one)
        // arrives.
        world.advance(60)
        api.answer([.success(Self.offer(proVia: "stripe"))])
        let world = self.world!
        api.onFetch { count in
            if count == 2 { await world.switchAccount(to: "uid-b") }
        }
        await model.settingsAppeared()
        XCTAssertEqual(api.fetches, 2)
        XCTAssertEqual(model.state, .nothing, "B shows nothing of A's, nor the late answer")

        world.switchAccount(to: "uid-a")
        XCTAssertEqual(model.state, .buy, "A's cache is unchanged: the late answer was dropped")
        await model.settingsAppeared()
        XCTAssertEqual(api.fetches, 3, "the dropped fetch gave back its minute, so A fetches again")
        XCTAssertEqual(model.state, .webBilledPro(link: UltraOfferPolicy.ultraAccountURL))
    }

    func test_sessionSaysUltra_thenReloadCancelled_nextAppearanceFetches() async throws {
        let api = offers([.success(Self.salesOpen)])
        let sessionAPI = try sessions(ultra: [true])
        let model = makeModel()
        await model.settingsAppeared()
        world.purchaseOutcome = .pending
        await model.buy()

        // Approved: the next foreground check says Ultra, and the reload it starts is cancelled.
        world.advance(10)
        api.answer([.failure(CancellationError()), .success(Self.appStorePlan)])
        await model.appBecameActive()
        XCTAssertEqual(sessionAPI.checks, 1)
        XCTAssertEqual(api.fetches, 2)
        XCTAssertNotEqual(model.state, .confirming(waitingForApproval: true))

        world.advance(10)
        await model.settingsAppeared()
        XCTAssertEqual(api.fetches, 3, "inside the minute of the pre-purchase fetch, the next appearance still reloads")
        XCTAssertEqual(model.state, Self.appStorePlanState)
    }

    /// The state passes the model's inputs to the policy unchanged: the storefront, the price, the build, the platform, the account.
    func test_state_passesTheModelsInputsToThePolicy() async {
        let webPro = Self.offer(proVia: "stripe")
        let rows: [(name: String, offer: AccountUltraOffer, setUp: (World) -> Void, expected: UltraOfferState)] = [
            ("sales open", Self.salesOpen, { _ in }, .buy),
            ("price not loaded", Self.salesOpen, { $0.price = nil }, .nothing),
            ("Mac", Self.salesOpen, { $0.isMac = true }, .buy),
            ("TestFlight, sandbox not allowed", Self.offer(sandboxOk: false), { $0.channel = .testFlight }, .nothing),
            ("TestFlight, sandbox allowed", Self.offer(salesOpen: false, sandboxOk: true), { $0.channel = .testFlight }, .buy),
            ("web Pro, US storefront", webPro, { _ in }, .webBilledPro(link: UltraOfferPolicy.ultraAccountURL)),
            ("web Pro, other storefront", webPro, { $0.storefront = "CAN" }, .webBilledPro(link: nil)),
            ("web Pro, no storefront", webPro, { $0.storefront = nil }, .webBilledPro(link: nil)),
        ]
        for row in rows {
            world = World()
            row.setUp(world)
            offers([.success(row.offer)])
            let model = makeModel()
            await model.settingsAppeared()
            XCTAssertEqual(model.state, row.expected, row.name)
        }
        world = World()
        offers([.success(Self.salesOpen)])
        let model = makeModel()
        await model.settingsAppeared()
        XCTAssertEqual(model.displayPrice, "$1.00")
        world.switchAccount(to: nil)
        XCTAssertEqual(model.state, .nothing, "no active YourPods account")
    }

    func test_settingsAppeared_withNoActiveAccount_fetchesNothing() async {
        let api = offers([.success(Self.salesOpen)])
        world.account = nil
        let model = makeModel()
        await model.settingsAppeared()
        XCTAssertEqual(api.fetches, 0)
        XCTAssertEqual(model.state, .nothing)
    }

    func test_accountSwitch_hidesButKeepsEachAccountsState() async throws {
        let api = offers([.success(Self.salesOpen)])
        let sessionAPI = try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        world.purchaseOutcome = .pending
        await model.buy()
        world.restoreOutcome = .otherAccount
        await model.restore()
        XCTAssertEqual(model.state, .confirming(waitingForApproval: true))
        XCTAssertEqual(model.message, .otherAccount)

        world.switchAccount(to: "uid-b")
        XCTAssertEqual(model.state, .nothing, "account B never sees account A's offer or confirmation, even before anything is fetched")
        XCTAssertNil(model.message, "nor its message")

        await model.settingsAppeared()
        XCTAssertEqual(api.fetches, 2, "the minute between fetches is per account")
        XCTAssertEqual(model.state, .buy, "account B shows its own answer, not confirming")
        XCTAssertNil(model.message)

        world.switchAccount(to: "uid-a")
        XCTAssertEqual(model.state, .confirming(waitingForApproval: true), "account A's purchase was hidden, never forgotten")
        XCTAssertEqual(model.message, .otherAccount)
        await model.settingsAppeared()
        XCTAssertEqual(api.fetches, 2, "account A's last fetch is kept too: no second fetch inside its minute")
        XCTAssertEqual(sessionAPI.checks, 1, "back on A while confirming: the one session check")
        XCTAssertEqual(model.state, .confirming(waitingForApproval: true))
    }

    func test_switchToNoAccountAndBack_staysConfirming() async throws {
        let offerAPI = offers([.success(Self.salesOpen), .success(Self.appStorePlan)])
        let sessionAPI = try sessions(ultra: [false, true])
        let model = makeModel()
        await model.settingsAppeared()
        let world = self.world!
        // Vault or gPodder becomes the active profile during the wait, and the app comes to the foreground.
        sleeper.onSleep { count in
            guard count == 1 else { return }
            await world.switchAccount(to: nil)
            await model.appBecameActive()
        }
        await model.buy()
        await model.waitForConfirmationForTesting()
        XCTAssertEqual(sessionAPI.checks, 1, "the wait ended with the account")
        XCTAssertEqual(model.state, .nothing)

        world.switchAccount(to: "uid-a")
        XCTAssertEqual(model.state, .confirming(waitingForApproval: false), "the paid purchase is still being confirmed")
        await model.appBecameActive()
        XCTAssertEqual(sessionAPI.checks, 2, "the one session check picks it up")
        XCTAssertEqual(offerAPI.fetches, 2)
        XCTAssertEqual(model.state, Self.appStorePlanState)
    }

    func test_accountSwitchDuringPurchase_storesTheOutcomeForTheBuyer() async throws {
        for outcome: UltraPurchaseOutcome in [.purchased, .pending] {
            world = World()
            sleeper = RecordingSleeper()
            let w = self.world!
            let offerAPI = offers([.success(Self.salesOpen)])
            let sessionAPI = try sessions(ultra: [false])
            let model = makeModel()
            w.switchAccount(to: "uid-b")
            await model.settingsAppeared()
            w.switchAccount(to: "uid-a")
            await model.settingsAppeared()
            XCTAssertEqual(offerAPI.fetches, 2, "\(outcome)")

            // The listener switches to account B while the App Store sheet is up for A.
            w.purchaseOutcome = outcome
            w.duringPurchase = { w.switchAccount(to: "uid-b") }
            await model.buy()
            await model.waitForConfirmationForTesting()

            XCTAssertEqual(model.state, .buy, "\(outcome): account B is unaffected")
            XCTAssertFalse(w.events.contains { $0.hasPrefix("record:") }, "\(outcome): nothing recorded while B is active")
            XCTAssertEqual(sessionAPI.checks, 0, "\(outcome): no wait for an account that is not active")
            XCTAssertEqual(sleeper.durations, [], "\(outcome)")

            w.switchAccount(to: "uid-a")
            XCTAssertEqual(model.state, .confirming(waitingForApproval: outcome == .pending),
                           "\(outcome): the outcome was kept for the account that bought")
            await model.appBecameActive()
            XCTAssertEqual(sessionAPI.checks, 1, "\(outcome): A active again, the one session check covers it")
        }
    }

    // MARK: - Buying

    func test_buy_confirms_withExactDelays() async throws {
        let offerAPI = offers([.success(Self.salesOpen), .success(Self.appStorePlan)])
        let sessionAPI = try sessions(ultra: [false, false, true])
        let model = makeModel()
        await model.settingsAppeared()
        XCTAssertEqual(model.state, .buy)

        await model.buy()
        XCTAssertEqual(model.state, .confirming(waitingForApproval: false), "buy() returns while the wait runs, so the sheet can close")
        await model.waitForConfirmationForTesting()

        XCTAssertEqual(sleeper.durations, [.seconds(2), .seconds(5)], "checked at once, then after 2 s and 5 s; Ultra on the third")
        XCTAssertEqual(sessionAPI.checks, 3)
        XCTAssertEqual(offerAPI.fetches, 2, "the offer is fetched once after the purchase confirms, inside the minute")
        XCTAssertEqual(model.state, Self.appStorePlanState)
        XCTAssertEqual(UltraOfferModel.confirmDelays, [.seconds(2), .seconds(5), .seconds(10), .seconds(30)])
    }

    func test_buy_timeout_staysConfirming_neverBuyAgain() async throws {
        let offerAPI = offers([.success(Self.salesOpen)])
        let sessionAPI = try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        await model.buy()
        await model.waitForConfirmationForTesting()

        XCTAssertEqual(sleeper.durations, UltraOfferModel.confirmDelays)
        XCTAssertEqual(sessionAPI.checks, 5)
        XCTAssertEqual(offerAPI.fetches, 1, "no reload while nothing is confirmed")
        XCTAssertEqual(model.state, .confirming(waitingForApproval: false), "the end of the wait is never an error")

        world.advance(60)
        await model.settingsAppeared()
        XCTAssertEqual(offerAPI.fetches, 2)
        XCTAssertEqual(model.state, .confirming(waitingForApproval: false), "a fresh offer that says sales open does not bring Buy back")

        await model.buy()
        XCTAssertEqual(world.purchases, 1, "never a second purchase while the first is being confirmed")
    }

    func test_buy_accountSwitchDuringWait_abandons() async throws {
        let offerAPI = offers([.success(Self.salesOpen)])
        let sessionAPI = try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        let world = self.world!
        sleeper.onSleep { count in
            if count == 1 { await world.switchAccount(to: "uid-b") }
        }
        await model.buy()
        await model.waitForConfirmationForTesting()

        XCTAssertEqual(sleeper.durations, [.seconds(2)])
        XCTAssertEqual(sessionAPI.checks, 1, "nothing is asked for account A once B is active")
        XCTAssertEqual(offerAPI.fetches, 1)
        XCTAssertEqual(model.state, .nothing)
        world.switchAccount(to: "uid-a")
        XCTAssertEqual(model.state, .confirming(waitingForApproval: false), "the abandoned wait leaves account A confirming")
    }

    /// The model cancels its wait as soon as an entry point sees the account change, rather than leaving the wait to notice at its
    /// next check.
    func test_buy_accountSwitchDuringWait_cancelsTheWait() async throws {
        offers([.success(Self.salesOpen)])
        let sessionAPI = try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        let world = self.world!
        sleeper.onSleep { count in
            guard count == 1 else { return }
            await world.switchAccount(to: "uid-b")
            await model.appBecameActive()
        }
        await model.buy()
        await model.waitForConfirmationForTesting()

        XCTAssertEqual(sleeper.cancelledAfterHook, [true], "the entry point that saw account B cancelled the sleeping wait")
        XCTAssertEqual(sleeper.durations, [.seconds(2)], "the cancelled wait sleeps no more")
        XCTAssertEqual(sessionAPI.checks, 1, "and asks no more")
    }

    /// While the wait runs, a Settings appearance leaves the asking to it: no extra session check, and one reload in all.
    func test_settingsAppeared_whileTheWaitRuns_leavesTheAskingToIt() async throws {
        let offerAPI = offers([.success(Self.salesOpen), .success(Self.appStorePlan)])
        let sessionAPI = try sessions(ultra: [false, true])
        let model = makeModel()
        await model.settingsAppeared()
        sleeper.onSleep { count in
            if count == 1 { await model.settingsAppeared() }
        }
        await model.buy()
        await model.waitForConfirmationForTesting()

        XCTAssertEqual(sessionAPI.checks, 2, "the wait's two checks only")
        XCTAssertEqual(offerAPI.fetches, 2, "reloaded once, after the wait's confirmation")
        XCTAssertEqual(sleeper.durations, [.seconds(2)])
        XCTAssertEqual(model.state, Self.appStorePlanState)
    }

    func test_buy_pending_isWaitingForApproval_andDoesNotPoll() async throws {
        offers([.success(Self.salesOpen)])
        let sessionAPI = try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        world.purchaseOutcome = .pending
        await model.buy()
        await model.waitForConfirmationForTesting()

        XCTAssertEqual(model.state, .confirming(waitingForApproval: true))
        XCTAssertEqual(sessionAPI.checks, 0)
        XCTAssertEqual(sleeper.durations, [])
        XCTAssertFalse(world.events.contains { $0.hasPrefix("record:") }, "Ask to Buy has not bought anything yet")

        // The next ordinary session check (launch, foreground, sync) turns Ultra on: confirming ends with it.
        world.sessionSaysUltra = true
        XCTAssertEqual(model.state, .nothing)
    }

    func test_buy_outcomes_table() async throws {
        let rows: [(outcome: UltraPurchaseOutcome, message: UltraOfferModel.Message?)] = [
            (.cancelled, nil), (.unavailable, nil), (.failed, .purchaseFailed), (.otherAccount, .otherAccount)
        ]
        for row in rows {
            world = World()
            offers([.success(Self.salesOpen)])
            let sessionAPI = try sessions(ultra: [false])
            let model = makeModel()
            await model.settingsAppeared()
            world.purchaseOutcome = row.outcome
            await model.buy()
            await model.waitForConfirmationForTesting()
            XCTAssertEqual(model.state, .buy, "\(row.outcome)")
            XCTAssertEqual(model.message, row.message, "\(row.outcome)")
            XCTAssertEqual(sessionAPI.checks, 0, "\(row.outcome)")
            XCTAssertEqual(world.events, ["purchase"], "\(row.outcome): nothing recorded")
        }
    }

    func test_buy_clearsTheLastMessage() async throws {
        offers([.success(Self.salesOpen)])
        try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        world.purchaseOutcome = .failed
        await model.buy()
        XCTAssertEqual(model.message, .purchaseFailed)
        world.purchaseOutcome = .cancelled
        await model.buy()
        XCTAssertNil(model.message, "a new attempt starts without the last one's message")
    }

    /// The purchase is recorded once, on `.purchased`, while the buying account is still active, before the server is asked. The other
    /// outcomes record nothing (`test_buy_outcomes_table`, `test_buy_pending_isWaitingForApproval_andDoesNotPoll`), nor does a purchase
    /// that ends after an account switch (`test_accountSwitchDuringPurchase_storesTheOutcomeForTheBuyer`). What the live closure records
    /// (the active profile's username, as the Pro sheet does, not the uid passed here) is pinned by `UltraOfferWiringTests`.
    func test_buy_recordsThePurchaseLikePro() async throws {
        offers([.success(Self.salesOpen), .success(Self.appStorePlan)])
        try sessions(ultra: [true])
        let model = makeModel()
        await model.settingsAppeared()
        await model.buy()
        await model.waitForConfirmationForTesting()
        let kinds = world.events.map { $0.hasPrefix("record:") ? "record" : $0 }
        XCTAssertEqual(kinds, ["purchase", "record", "apply"], "recorded once, after the purchase and before the first session check")
    }

    func test_buy_reentry_startsOnePurchase() async throws {
        offers([.success(Self.salesOpen)])
        try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        let gate = Gate()
        world.duringPurchase = { await gate.wait() }
        world.purchaseOutcome = .pending
        XCTAssertFalse(model.isBuying)
        let first = Task { await model.buy() }
        for _ in 0..<1_000 where world.purchases == 0 { await Task.yield() }
        XCTAssertEqual(world.purchases, 1)
        XCTAssertTrue(model.isBuying, "the view disables Subscribe while this is true")

        // Not awaited before the gate opens: a second purchase that did start would wait on the gate too.
        let second = Task { await model.buy() }
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(world.purchases, 1, "a second buy() while the first is in flight starts nothing")

        gate.open()
        await first.value
        await second.value
        XCTAssertFalse(model.isBuying)
        XCTAssertEqual(model.state, .confirming(waitingForApproval: true))
    }

    func test_restore_reentry_startsOneRestore() async throws {
        offers([.success(Self.salesOpen)])
        try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        let gate = Gate()
        world.duringRestore = { await gate.wait() }
        world.restoreOutcome = .cancelled
        let first = Task { await model.restore() }
        for _ in 0..<1_000 where world.restores == 0 { await Task.yield() }
        XCTAssertEqual(world.restores, 1)
        XCTAssertTrue(model.isRestoring)

        let second = Task { await model.restore() }
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(world.restores, 1, "a second restore() while the first is in flight starts nothing")

        gate.open()
        await first.value
        await second.value
        XCTAssertEqual(world.restores, 1, "and none after the first finishes")
        XCTAssertFalse(model.isRestoring)
    }

    func test_buyFromAnotherAccount_whileAPurchaseIsSuspended_startsNoPurchase() async throws {
        offers([.success(Self.salesOpen)])
        try sessions(ultra: [false])
        let model = makeModel()
        world.switchAccount(to: "uid-b")
        await model.settingsAppeared()
        world.switchAccount(to: "uid-a")
        await model.settingsAppeared()
        let gate = Gate()
        world.duringPurchase = { await gate.wait() }
        world.purchaseOutcome = .pending
        let first = Task { await model.buy() }
        for _ in 0..<1_000 where world.purchases == 0 { await Task.yield() }
        XCTAssertEqual(world.purchases, 1)

        // The App Store sheet is up for A; the listener switches to B, whose Settings still offers Buy.
        world.switchAccount(to: "uid-b")
        XCTAssertEqual(model.state, .buy)
        let second = Task { await model.buy() }
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(world.purchases, 1, "one purchase at a time, whichever account asks")

        gate.open()
        await first.value
        await second.value
        XCTAssertEqual(world.purchases, 1)
        XCTAssertEqual(model.state, .buy, "B bought nothing")
        world.switchAccount(to: "uid-a")
        XCTAssertEqual(model.state, .confirming(waitingForApproval: true), "A's purchase is A's")
    }

    /// A message that arrived while the purchase was in flight (here, a restore that failed) does not sit beside a purchase that
    /// went through.
    func test_purchased_clearsAnEarlierMessage() async throws {
        let rows: [(outcome: UltraPurchaseOutcome, state: UltraOfferState)] = [
            (.purchased, .confirming(waitingForApproval: false)), (.pending, .confirming(waitingForApproval: true))
        ]
        for row in rows {
            world = World()
            offers([.success(Self.salesOpen)])
            try sessions(ultra: [false])
            let model = makeModel()
            await model.settingsAppeared()
            let gate = Gate()
            world.duringPurchase = { await gate.wait() }
            world.purchaseOutcome = row.outcome
            let buying = Task { await model.buy() }
            for _ in 0..<1_000 where world.purchases == 0 { await Task.yield() }
            world.restoreOutcome = .failed
            await model.restore()
            XCTAssertEqual(model.message, .restoreFailed, "\(row.outcome): set while the purchase was in flight")

            gate.open()
            await buying.value
            await model.waitForConfirmationForTesting()
            XCTAssertNil(model.message, "\(row.outcome)")
            XCTAssertEqual(model.state, row.state, "\(row.outcome)")
        }
    }

    // MARK: - Checking the session while confirming

    func test_appBecameActive_whileConfirming_checksSessionOnce() async throws {
        let offerAPI = offers([.success(Self.salesOpen), .success(Self.appStorePlan)])
        let sessionAPI = try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()

        await model.appBecameActive()
        XCTAssertEqual(sessionAPI.checks, 0, "nothing to confirm, nothing asked")

        world.purchaseOutcome = .pending
        await model.buy()
        await model.appBecameActive()
        XCTAssertEqual(sessionAPI.checks, 1)
        XCTAssertEqual(sleeper.durations, [], "one check, not the long wait")
        XCTAssertEqual(offerAPI.fetches, 1, "the foreground never fetches the offer")
        XCTAssertEqual(model.state, .confirming(waitingForApproval: true))

        sessionAPI.answer([try Self.session(ultra: true)])
        await model.appBecameActive()
        XCTAssertEqual(sessionAPI.checks, 2)
        XCTAssertEqual(offerAPI.fetches, 2, "Ultra confirmed: the offer is reloaded once")
        XCTAssertEqual(model.state, Self.appStorePlanState)

        await model.appBecameActive()
        XCTAssertEqual(sessionAPI.checks, 2, "confirmed: nothing more to ask")
    }

    func test_settingsAppeared_whileConfirming_checksSessionOnce() async throws {
        let offerAPI = offers([.success(Self.salesOpen), .success(Self.appStorePlan)])
        let sessionAPI = try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        world.purchaseOutcome = .pending
        await model.buy()

        world.advance(10)
        await model.settingsAppeared()
        XCTAssertEqual(sessionAPI.checks, 1)
        XCTAssertEqual(sleeper.durations, [])
        XCTAssertEqual(offerAPI.fetches, 1, "inside the minute")
        XCTAssertEqual(model.state, .confirming(waitingForApproval: true))

        sessionAPI.answer([try Self.session(ultra: true)])
        world.advance(10)
        await model.settingsAppeared()
        XCTAssertEqual(sessionAPI.checks, 2)
        XCTAssertEqual(offerAPI.fetches, 2, "Ultra confirmed: reloaded once, whatever the minute says")
        XCTAssertEqual(model.state, Self.appStorePlanState)
    }

    func test_overlappingChecksWhileConfirming_sendOneSessionCheck() async throws {
        let offerAPI = offers([.success(Self.salesOpen), .success(Self.appStorePlan)])
        let sessionAPI = try sessions(ultra: [true])
        let model = makeModel()
        await model.settingsAppeared()
        world.purchaseOutcome = .pending
        await model.buy()
        // While the first check is in flight, the app comes to the foreground and Settings appears again.
        sessionAPI.onValidate { count in
            guard count == 1 else { return }
            await model.appBecameActive()
            await model.settingsAppeared()
        }
        world.advance(60)
        await model.settingsAppeared()

        XCTAssertEqual(sessionAPI.checks, 1, "one session check for the three overlapping calls")
        XCTAssertEqual(offerAPI.fetches, 2, "and one reload")
        XCTAssertEqual(model.state, Self.appStorePlanState)
    }

    // MARK: - Restoring

    func test_restore_otherAccount_setsMessage() async throws {
        // A restore that fails says it could not check, never the purchase's failure text.
        let rows: [(outcome: UltraPurchaseOutcome, message: UltraOfferModel.Message?)] = [
            (.otherAccount, .otherAccount), (.failed, .restoreFailed), (.cancelled, nil), (.unavailable, nil)
        ]
        for row in rows {
            world = World()
            offers([.success(Self.salesOpen)])
            let sessionAPI = try sessions(ultra: [false])
            let model = makeModel()
            await model.settingsAppeared()
            world.restoreOutcome = row.outcome
            await model.restore()
            XCTAssertEqual(model.message, row.message, "\(row.outcome)")
            XCTAssertEqual(model.state, .buy, "\(row.outcome)")
            XCTAssertEqual(sessionAPI.checks, 0, "\(row.outcome)")
        }
    }

    func test_restore_completed_withoutUltra_saysNothingToRestore_andNeverConfirms() async throws {
        let offerAPI = offers([.success(Self.salesOpen)])
        let sessionAPI = try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        await model.restore()
        await model.waitForConfirmationForTesting()

        XCTAssertEqual(sessionAPI.checks, 1, "one session check, never the wait")
        XCTAssertEqual(sleeper.durations, [])
        XCTAssertEqual(model.message, .nothingToRestore)
        XCTAssertEqual(model.state, .buy, "a completed restore is not a purchase")
        XCTAssertEqual(offerAPI.fetches, 1)
        XCTAssertEqual(world.events, ["restore", "apply"], "nothing recorded as bought")
    }

    /// A completed restore without RevenueCat's Ultra asks the session once. A check that cannot be made, no session client to ask, or a
    /// restore the store could not finish is "couldn't check": never "nothing found" (unknown is not nothing), and never the purchase's
    /// failure text, which promises Ultra if the listener was charged.
    func test_restore_noEntitlement_sessionCheckFails_saysRestoreFailed() async throws {
        let rows = ["session check fails", "no session client", "the restore itself fails"]
        for row in rows {
            world = World()
            let offerAPI = offers([.success(Self.salesOpen)])
            let sessionAPI = try sessions(ultra: [false])
            switch row {
            case "no session client": world.sessionAPI = nil
            case "the restore itself fails": world.restoreOutcome = .failed
            default: sessionAPI.fail(with: YourPodsProError.connectionFailed(host: "sync.yourpods.app", reason: "offline"))
            }
            let model = makeModel()
            await model.settingsAppeared()
            await model.restore()
            XCTAssertEqual(model.message, .restoreFailed, row)
            XCTAssertEqual(model.state, .buy, row)
            XCTAssertEqual(offerAPI.fetches, 1, row)
            XCTAssertEqual(sleeper.durations, [], "\(row): never the wait")
        }
    }

    /// A restore that RevenueCat answers with the Ultra entitlement is a purchase the server has not confirmed yet: no message, the state
    /// is confirming (RevenueCat says paid), and the purchase's confirmation wait runs on its usual delays, so Ultra comes on without the
    /// listener leaving the sheet. A restore is never recorded as a purchase.
    func test_restore_withRcEntitlement_confirms_andWaits() async throws {
        let offerAPI = offers([.success(Self.salesOpen), .success(Self.appStorePlan)])
        let sessionAPI = try sessions(ultra: [false, false, true])
        let model = makeModel()
        await model.settingsAppeared()
        let world = self.world!
        world.duringRestore = { world.rcUltra = true }

        await model.restore()
        XCTAssertNil(model.message, "not 'nothing to restore'")
        XCTAssertEqual(model.state, .confirming(waitingForApproval: false))
        await model.waitForConfirmationForTesting()

        XCTAssertEqual(sleeper.durations, [.seconds(2), .seconds(5)], "the purchase's wait, on its delays; Ultra on the third check")
        XCTAssertEqual(sessionAPI.checks, 3)
        XCTAssertEqual(offerAPI.fetches, 2, "reloaded once when the server said Ultra")
        XCTAssertEqual(model.state, Self.appStorePlanState)
        XCTAssertFalse(world.events.contains { $0.hasPrefix("record:") }, "a restore is not recorded as bought")
    }

    func test_restore_completed_withUltra_refetches() async throws {
        let offerAPI = offers([.success(Self.salesOpen), .success(Self.appStorePlan)])
        let sessionAPI = try sessions(ultra: [true])
        let model = makeModel()
        await model.settingsAppeared()
        await model.restore()

        XCTAssertEqual(sessionAPI.checks, 1)
        XCTAssertEqual(offerAPI.fetches, 2, "reloaded once, inside the minute")
        XCTAssertNil(model.message)
        XCTAssertEqual(model.state, Self.appStorePlanState)
    }

    // MARK: - The Ultra offering, retried once

    /// The Ultra price is missing when Settings appears: the model asks for the offering once more before it loads the offer, so the
    /// listener sees Buy without a relaunch. Once the price has loaded it asks nothing; the callee keeps "once per launch per account"
    /// for a retry that did not help (`UltraPurchaseTests`, `UltraOfferWiringTests`).
    func test_missingOffering_isRetriedOnce_thenBuy() async {
        let api = offers([.success(Self.salesOpen)])
        world.price = nil
        let world = self.world!
        world.onRetry = {
            XCTAssertEqual(api.fetches, 0, "asked before the offer is loaded")
            world.price = "$1.00"
        }
        let model = makeModel()

        await model.settingsAppeared()
        XCTAssertEqual(world.retries, 1)
        XCTAssertEqual(model.state, .buy)

        world.advance(60)
        await model.settingsAppeared()
        XCTAssertEqual(world.retries, 1, "the price has loaded: a second appearance does not ask again")
        XCTAssertEqual(api.fetches, 2)

        self.world = World()
        self.world.price = nil
        self.world.isMac = true
        offers([.success(Self.salesOpen)])
        self.world.onRetry = { [weak retryWorld = self.world] in retryWorld?.price = "$1.00" }
        let mac = makeModel()
        await mac.settingsAppeared()
        XCTAssertEqual(self.world.retries, 1, "the Mac retries the offering when its price is missing")
        XCTAssertEqual(mac.state, .buy)

        self.world = World()
        self.world.account = nil
        self.world.price = nil
        let signedOut = makeModel()
        await signedOut.settingsAppeared()
        XCTAssertEqual(self.world.retries, 0, "no active YourPods account, nothing asked")
    }

    // MARK: - Paid, awaiting the server (RevenueCat says Ultra, the session does not)

    /// A relaunch inside the webhook window keeps no purchase in memory; RevenueCat's snapshot still says the listener has paid. They
    /// see "being confirmed", never Buy, and a `buy()` that somehow comes in starts nothing.
    func test_relaunch_rcSaysUltra_sessionDoesNot_showsConfirming_neverBuy() async throws {
        offers([.success(Self.salesOpen)])
        try sessions(ultra: [false])
        world.rcUltra = true
        let model = makeModel()
        XCTAssertEqual(model.state, .confirming(waitingForApproval: false), "confirming before any offer is fetched")

        await model.settingsAppeared()
        XCTAssertEqual(model.state, .confirming(waitingForApproval: false), "an answer that says sales open does not bring Buy back")
        await model.buy()
        XCTAssertEqual(world.purchases, 0, "never a second charge")
        XCTAssertEqual(sleeper.durations, [], "no long wait from this state")

        world.rcUltra = false
        XCTAssertEqual(model.state, .buy, "control: it is RevenueCat's entitlement that holds Buy back")
    }

    /// Ask to Buy approved: RevenueCat now has the entitlement, so the line says the purchase is being confirmed, not waiting for approval.
    func test_askToBuyApproved_rcSaysUltra_isBeingConfirmed() async throws {
        offers([.success(Self.salesOpen)])
        try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        world.purchaseOutcome = .pending
        await model.buy()
        XCTAssertEqual(model.state, .confirming(waitingForApproval: true))
        world.rcUltra = true
        XCTAssertEqual(model.state, .confirming(waitingForApproval: false))
    }

    /// While RevenueCat says paid and the session does not say Ultra, a Settings appearance or a return to the foreground asks
    /// `/auth/session` once, as while confirming, at most once a minute (`test_paidAwaitingServer_checksTheSessionAtMostOnceAMinute`), and
    /// never starts the long wait. Once the session says Ultra the offer reloads to the plan, and nothing more is asked however often the
    /// app comes back: RevenueCat keeps the entitlement for as long as the listener subscribes.
    func test_rcSaysUltra_settingsAppeared_checksSessionOnce_thenPlan() async throws {
        let offerAPI = offers([.success(Self.salesOpen), .success(Self.appStorePlan)])
        let sessionAPI = try sessions(ultra: [false, false, true])
        world.rcUltra = true
        let model = makeModel()

        await model.settingsAppeared()
        XCTAssertEqual(sessionAPI.checks, 1, "one check for the appearance")
        XCTAssertEqual(offerAPI.fetches, 1)
        XCTAssertEqual(model.state, .confirming(waitingForApproval: false))

        world.advance(60)
        await model.appBecameActive()
        XCTAssertEqual(sessionAPI.checks, 2, "one check for the foreground, a minute later")
        XCTAssertEqual(offerAPI.fetches, 1, "the foreground never fetches the offer")

        world.advance(60)
        await model.settingsAppeared()
        XCTAssertEqual(sessionAPI.checks, 3, "one check for the next appearance")
        XCTAssertEqual(offerAPI.fetches, 2, "the session said Ultra: reloaded once")
        XCTAssertEqual(model.state, Self.appStorePlanState)

        for _ in 0..<2 { await model.appBecameActive() }
        world.advance(10)
        await model.settingsAppeared()
        XCTAssertEqual(sessionAPI.checks, 3, "Ultra is on: RevenueCat's lasting entitlement asks nothing more")
        XCTAssertEqual(sleeper.durations, [], "never the long wait")
    }

    /// "Paid, awaiting the server" alone (RevenueCat says paid, the session does not say Ultra, no purchase in this launch and no check owed
    /// after a failed purchase) asks `/auth/session` at most once a minute per account, by the model's clock. The server may never grant it
    /// (a sandbox purchase by an account not enabled for testing; the same Apple purchase active on another account), and without the
    /// minute every Settings appearance and every return to the foreground would ask again.
    func test_paidAwaitingServer_checksTheSessionAtMostOnceAMinute() async throws {
        let offerAPI = offers([.success(Self.salesOpen)])
        let sessionAPI = try sessions(ultra: [false])
        world.rcUltra = true
        let model = makeModel()
        let start = world.now
        let settings: @MainActor (UltraOfferModel) async -> Void = { await $0.settingsAppeared() }
        let foreground: @MainActor (UltraOfferModel) async -> Void = { await $0.appBecameActive() }
        let rows: [(at: TimeInterval, name: String, account: String, call: @MainActor (UltraOfferModel) async -> Void, checks: Int)] = [
            (0, "Settings", "uid-a", settings, 1),
            (10, "the foreground", "uid-a", foreground, 1),
            (20, "Settings", "uid-a", settings, 1),
            (40, "the foreground", "uid-a", foreground, 1),
            (59.9, "Settings", "uid-a", settings, 1),
            (60, "the foreground, a minute after the check", "uid-a", foreground, 2),
            (61, "Settings", "uid-a", settings, 2),
            (62, "another account: its own minute", "uid-b", settings, 3),
            (63, "back to the first account, inside its minute", "uid-a", foreground, 3),
            (120, "Settings, a minute after the second check", "uid-a", settings, 4),
        ]
        for row in rows {
            world.now = start.addingTimeInterval(row.at)
            world.switchAccount(to: row.account)
            await row.call(model)
            XCTAssertEqual(sessionAPI.checks, row.checks, "+\(row.at) s, \(row.name)")
            XCTAssertEqual(model.state, .confirming(waitingForApproval: false), "+\(row.at) s: still being confirmed")
        }
        XCTAssertEqual(sleeper.durations, [], "never the long wait")
        XCTAssertGreaterThan(offerAPI.fetches, 0)

        // A minute skipped is not a reason to ask about the answer that appearance fetches: an answer with a live subscription asks the
        // session once, unless a check went out less than a minute ago.
        world = World()
        let stale = offers([.success(Self.appStorePlan)])
        let staleSession = try sessions(ultra: [false])
        let staleModel = makeModel()
        let staleStart = world.now
        await staleModel.settingsAppeared()
        XCTAssertEqual(staleSession.checks, 1, "a live subscription, a stale session: one check")
        world.rcUltra = true
        world.now = staleStart.addingTimeInterval(30)
        await staleModel.appBecameActive()
        XCTAssertEqual(staleSession.checks, 2, "RevenueCat now says paid: one check")
        world.now = staleStart.addingTimeInterval(60)
        await staleModel.settingsAppeared()
        XCTAssertEqual(stale.fetches, 2, "the offer's own minute has passed")
        XCTAssertEqual(staleSession.checks, 2, "the check from thirty seconds ago stands for the answer just fetched")
    }

    /// The minute is for "paid, awaiting the server" alone. A purchase made in this launch is confirmed as before: after its wait, each
    /// Settings appearance and each return to the foreground asks once, however close together.
    func test_aPurchaseInThisLaunch_isNotHeldToTheMinute() async throws {
        offers([.success(Self.salesOpen)])
        let sessionAPI = try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        let world = self.world!
        // The purchase's snapshot carries the entitlement, as RevenueCat's does.
        world.duringPurchase = { world.rcUltra = true }
        await model.buy()
        await model.waitForConfirmationForTesting()
        XCTAssertEqual(sessionAPI.checks, 5, "the wait's five checks")

        world.advance(1)
        await model.settingsAppeared()
        world.advance(1)
        await model.appBecameActive()
        world.advance(1)
        await model.settingsAppeared()
        XCTAssertEqual(sessionAPI.checks, 8, "one check for each call, inside the minute")
        XCTAssertEqual(model.state, .confirming(waitingForApproval: false))
    }

    /// The check a failed purchase arms is not held to the minute either: it goes out on the next call even when a "paid, awaiting the
    /// server" check went out seconds before. Once it is used, only the minute's checks remain.
    func test_anArmedPostFailureCheck_isNotHeldToTheMinute() async throws {
        offers([.success(Self.salesOpen)])
        let sessionAPI = try sessions(ultra: [false])
        world.rcUltra = true
        let model = makeModel()
        await model.settingsAppeared()
        XCTAssertEqual(sessionAPI.checks, 1, "precondition: the minute's check, just now")

        // RevenueCat's snapshot no longer shows the entitlement, so the offer is Buy again; the purchase fails after the charge, and the
        // snapshot it leaves shows the entitlement once more.
        world.rcUltra = false
        XCTAssertEqual(model.state, .buy, "precondition")
        let world = self.world!
        world.advance(5)
        world.purchaseOutcome = .failed
        world.duringPurchase = { world.rcUltra = true }
        await model.buy()
        XCTAssertEqual(model.message, .purchaseFailed)

        world.advance(5)
        await model.appBecameActive()
        XCTAssertEqual(sessionAPI.checks, 2, "the armed check goes out ten seconds after the minute's check")
        world.advance(5)
        await model.appBecameActive()
        await model.settingsAppeared()
        XCTAssertEqual(sessionAPI.checks, 2, "used once; the minute holds the rest")
    }

    /// Overlapping entry points send one check while RevenueCat says paid, as while confirming.
    func test_rcSaysUltra_overlappingCalls_sendOneSessionCheck() async throws {
        let offerAPI = offers([.success(Self.appStorePlan)])
        let sessionAPI = try sessions(ultra: [true])
        world.rcUltra = true
        let model = makeModel()
        sessionAPI.onValidate { count in
            guard count == 1 else { return }
            await model.appBecameActive()
            await model.settingsAppeared()
        }
        await model.settingsAppeared()
        XCTAssertEqual(sessionAPI.checks, 1, "one session check for the three overlapping calls")
        XCTAssertEqual(offerAPI.fetches, 1, "and one reload")
        XCTAssertEqual(model.state, Self.appStorePlanState)
    }

    // MARK: - An overdue confirmation

    /// "Being confirmed" is overdue when nothing in this launch is still on its way to confirm it and the server has been asked. Either
    /// this launch's confirmation wait ran out, or the account is only "paid, awaiting the server" (no purchase made in this launch) and a
    /// session check made in this launch has answered "not Ultra". Never while a wait runs, so a relaunch inside the webhook window first
    /// shows the ordinary "being confirmed"; never for Ask to Buy; never for anything that is not "being confirmed".
    func test_confirmingIsOverdue_table() async throws {
        /// Sets the row up and returns what it saw while a wait it started was running (nil when it started none).
        typealias Setup = @MainActor (UltraOfferModel, World, RecordingSleeper) async throws -> Bool?
        /// Whether `model` is overdue as `start()` returns and at the first sleep of the wait it starts; waits for that wait to end.
        func whileItRuns(_ model: UltraOfferModel, _ sleeper: RecordingSleeper, _ start: @MainActor () async -> Void) async -> Bool {
            let seen = SeenFlag()
            sleeper.onSleep { count in
                if count == 1 { seen.value = await model.confirmingIsOverdue }
            }
            await start()
            let atOnce = model.confirmingIsOverdue
            await model.waitForConfirmationForTesting()
            XCTAssertFalse(sleeper.durations.isEmpty, "the wait slept, so its first sleep was seen")
            return atOnce || seen.value
        }
        let rows: [(name: String, setUp: Setup, state: UltraOfferState?, overdue: Bool)] = [
            ("a purchase in this launch: not while its wait runs; overdue once it has run out", { model, _, sleeper in
                await model.settingsAppeared()
                return await whileItRuns(model, sleeper) { await model.buy() }
            }, .confirming(waitingForApproval: false), true),
            ("paid, awaiting the server, after a relaunch, before any check", { _, world, _ in
                world.rcUltra = true
                return nil
            }, .confirming(waitingForApproval: false), false),
            ("paid, awaiting the server, after a relaunch, the session check failed", { model, world, _ in
                world.rcUltra = true
                world.sessionAPI?.fail(with: YourPodsProError.connectionFailed(host: "sync.yourpods.app", reason: "offline"))
                await model.settingsAppeared()
                return nil
            }, .confirming(waitingForApproval: false), false),
            ("paid, awaiting the server, after a relaunch, no session client to ask", { model, world, _ in
                world.rcUltra = true
                world.sessionAPI = nil
                await model.settingsAppeared()
                return nil
            }, .confirming(waitingForApproval: false), false),
            ("paid, awaiting the server, after a relaunch, one check answered not Ultra", { model, world, _ in
                world.rcUltra = true
                await model.settingsAppeared()
                return nil
            }, .confirming(waitingForApproval: false), true),
            ("a failed purchase that RevenueCat then shows as paid, before its owed check", { model, world, _ in
                await model.settingsAppeared()
                world.purchaseOutcome = .failed
                world.duringPurchase = { world.rcUltra = true }
                await model.buy()
                return nil
            }, .confirming(waitingForApproval: false), false),
            ("a failed purchase that RevenueCat then shows as paid, its owed check answered not Ultra", { model, world, _ in
                await model.settingsAppeared()
                world.purchaseOutcome = .failed
                world.duringPurchase = { world.rcUltra = true }
                await model.buy()
                await model.appBecameActive()
                return nil
            }, .confirming(waitingForApproval: false), true),
            // A "not Ultra" answered before the listener paid says nothing about the payment: a purchase that starts forgets it.
            ("an earlier nothing-to-restore, then a failed purchase RevenueCat shows as paid, before its owed check", { model, world, _ in
                await model.settingsAppeared()
                await model.restore()
                XCTAssertEqual(model.message, .nothingToRestore, "precondition: the server said no before the payment")
                world.purchaseOutcome = .failed
                world.duringPurchase = { world.rcUltra = true }
                await model.buy()
                return nil
            }, .confirming(waitingForApproval: false), false),
            ("an earlier nothing-to-restore, then a failed purchase RevenueCat shows as paid, its owed check answered not Ultra", { model, world, _ in
                await model.settingsAppeared()
                await model.restore()
                world.purchaseOutcome = .failed
                world.duringPurchase = { world.rcUltra = true }
                await model.buy()
                await model.appBecameActive()
                return nil
            }, .confirming(waitingForApproval: false), true),
            ("an earlier wait that ran out, then a failed purchase RevenueCat shows as paid, before its owed check", { model, world, _ in
                await model.settingsAppeared()
                world.duringRestore = { world.rcUltra = true }
                await model.restore()
                await model.waitForConfirmationForTesting()
                XCTAssertTrue(model.confirmingIsOverdue, "precondition: the restore's wait ran out")
                world.rcUltra = false
                XCTAssertEqual(model.state, .buy, "precondition: RevenueCat no longer shows it, so the offer is Buy")
                world.purchaseOutcome = .failed
                world.duringPurchase = { world.rcUltra = true }
                await model.buy()
                return nil
            }, .confirming(waitingForApproval: false), false),
            ("a restore that finds RevenueCat's entitlement: not while its wait runs; overdue once it has run out", { model, world, sleeper in
                await model.settingsAppeared()
                world.duringRestore = { world.rcUltra = true }
                return await whileItRuns(model, sleeper) { await model.restore() }
            }, .confirming(waitingForApproval: false), true),
            ("Ask to Buy", { model, world, _ in
                await model.settingsAppeared()
                world.purchaseOutcome = .pending
                await model.buy()
                await model.appBecameActive()
                return nil
            }, .confirming(waitingForApproval: true), false),
            ("Ask to Buy, approved: RevenueCat shows it, the purchase is this launch's", { model, world, _ in
                await model.settingsAppeared()
                world.purchaseOutcome = .pending
                await model.buy()
                world.rcUltra = true
                await model.appBecameActive()
                return nil
            }, .confirming(waitingForApproval: false), false),
            ("the session says Ultra: not being confirmed at all", { model, world, _ in
                world.rcUltra = true
                world.sessionSaysUltra = true
                await model.settingsAppeared()
                return nil
            }, nil, false),
            ("Buy", { model, _, _ in
                await model.settingsAppeared()
                return nil
            }, .buy, false),
            ("no active account", { model, world, _ in
                world.rcUltra = true
                world.account = nil
                await model.settingsAppeared()
                return nil
            }, .nothing, false),
        ]
        for row in rows {
            world = World()
            sleeper = RecordingSleeper()
            offers([.success(Self.salesOpen), .success(Self.appStorePlan)])
            try sessions(ultra: [false])
            let model = makeModel()
            let duringTheWait = try await row.setUp(model, world, sleeper)
            await model.waitForConfirmationForTesting()
            if let state = row.state {
                XCTAssertEqual(model.state, state, "\(row.name): precondition")
            } else {
                XCTAssertFalse({ if case .confirming = model.state { true } else { false } }(), "\(row.name): not confirming")
            }
            if let duringTheWait {
                XCTAssertFalse(duringTheWait, "\(row.name): not overdue while the wait runs")
            }
            XCTAssertEqual(model.confirmingIsOverdue, row.overdue, row.name)
        }
    }

    /// The overdue flag is observable: an open sheet redraws when this launch's wait runs out, and when the session first answers "not
    /// Ultra" for an account that is only paid and awaiting the server, though neither the wait nor the check is itself observed.
    func test_confirmingIsOverdue_isObserved_whenTheWaitRunsOut_andWhenTheSessionSaysNo() async throws {
        offers([.success(Self.salesOpen)])
        try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        await model.buy()
        XCTAssertFalse(model.confirmingIsOverdue, "precondition: the wait has not run yet")
        let changed = SeenFlag()
        withObservationTracking({ _ = model.confirmingIsOverdue }, onChange: { changed.value = true })
        await model.waitForConfirmationForTesting()
        XCTAssertTrue(changed.value, "the sheet hears that the wait ran out")
        XCTAssertTrue(model.confirmingIsOverdue)

        world = World()
        world.rcUltra = true
        offers([.success(Self.salesOpen)])
        try sessions(ultra: [false])
        let relaunched = makeModel()
        XCTAssertFalse(relaunched.confirmingIsOverdue, "precondition: nothing asked yet")
        let answered = SeenFlag()
        withObservationTracking({ _ = relaunched.confirmingIsOverdue }, onChange: { answered.value = true })
        await relaunched.appBecameActive()
        XCTAssertTrue(answered.value, "the sheet hears the session's 'not Ultra'")
        XCTAssertTrue(relaunched.confirmingIsOverdue)
    }

    /// Restore Purchases from the overdue sheet, once a wait has already run out in this launch and RevenueCat already shows the
    /// entitlement: one session check, never a second five-check wait. Not Ultra: it stays overdue, with no message. The check fails: the
    /// restore could not check. Ultra: the usual path, the offer reloads to the plan.
    func test_restoreWhileOverdue_afterAWaitHasRunOut_asksTheSessionOnce() async throws {
        let offerAPI = offers([.success(Self.salesOpen), .success(Self.appStorePlan)])
        let sessionAPI = try sessions(ultra: [false])
        let model = makeModel()
        await model.settingsAppeared()
        let world = self.world!
        world.duringPurchase = { world.rcUltra = true }
        await model.buy()
        await model.waitForConfirmationForTesting()
        XCTAssertTrue(model.confirmingIsOverdue, "precondition: the purchase's wait ran out")
        XCTAssertEqual(sessionAPI.checks, 5)
        XCTAssertEqual(sleeper.durations, UltraOfferModel.confirmDelays)

        await model.restore()
        await model.waitForConfirmationForTesting()
        XCTAssertEqual(sessionAPI.checks, 6, "not Ultra: one check")
        XCTAssertEqual(sleeper.durations, UltraOfferModel.confirmDelays, "no second wait")
        XCTAssertNil(model.message, "no message: the sheet already says what to do")
        XCTAssertTrue(model.confirmingIsOverdue, "still overdue")

        sessionAPI.fail(with: YourPodsProError.connectionFailed(host: "sync.yourpods.app", reason: "offline"))
        await model.restore()
        await model.waitForConfirmationForTesting()
        XCTAssertEqual(sessionAPI.checks, 7, "the check fails: one check")
        XCTAssertEqual(model.message, .restoreFailed)
        XCTAssertTrue(model.confirmingIsOverdue)
        XCTAssertEqual(sleeper.durations, UltraOfferModel.confirmDelays, "no second wait")

        let ultra = try sessions(ultra: [true])
        await model.restore()
        await model.waitForConfirmationForTesting()
        XCTAssertEqual(ultra.checks, 1, "Ultra: one check")
        XCTAssertEqual(offerAPI.fetches, 2, "and the usual reload")
        XCTAssertEqual(model.state, Self.appStorePlanState)
        XCTAssertNil(model.message)
        XCTAssertFalse(model.confirmingIsOverdue)
        XCTAssertEqual(sleeper.durations, UltraOfferModel.confirmDelays, "no second wait")
    }

    /// The first restore of a launch that finds RevenueCat's entitlement starts the ordinary wait, even from the overdue sheet of an account
    /// that is only paid and awaiting the server: "being confirmed" while it runs, overdue again once it has run out.
    func test_firstRestoreThatFindsTheEntitlement_startsTheWait_evenWhenOverdue() async throws {
        offers([.success(Self.salesOpen)])
        let sessionAPI = try sessions(ultra: [false])
        world.rcUltra = true
        let model = makeModel()
        await model.settingsAppeared()
        XCTAssertTrue(model.confirmingIsOverdue, "precondition: asked once, not Ultra")
        XCTAssertEqual(sessionAPI.checks, 1)

        await model.restore()
        XCTAssertFalse(model.confirmingIsOverdue, "the wait is running")
        await model.waitForConfirmationForTesting()
        XCTAssertEqual(sleeper.durations, UltraOfferModel.confirmDelays, "the ordinary wait")
        XCTAssertEqual(sessionAPI.checks, 6, "its five checks")
        XCTAssertTrue(model.confirmingIsOverdue, "overdue again once it has run out")
        XCTAssertNil(model.message)
    }

    /// The build may sell test purchases: development and TestFlight, never an App Store build or one whose channel is not known.
    func test_isSandboxBuild_isTheChannel() {
        let rows: [(channel: BuildChannel, sandbox: Bool)] = [(.development, true), (.testFlight, true), (.appStore, false), (.unknown, false)]
        XCTAssertEqual(Set(rows.map(\.channel)), Set(BuildChannel.allCases), "every channel has a row")
        for row in rows {
            world.channel = row.channel
            XCTAssertEqual(makeModel().isSandboxBuild, row.sandbox, "\(row.channel)")
        }
    }

    // MARK: - A stale session (the offer shows a live subscription)

    /// An answer that shows a live subscription while the session does not say Ultra means the session is stale: one check turns Ultra on
    /// and the offer reloads. Not for a subscription that is not live, nor when the session already says Ultra.
    func test_offerWithLiveSubscription_staleSession_checksOnce_andTurnsUltraOn() async throws {
        func subscribed(_ status: String?) -> AccountUltraOffer {
            Self.offer(subscription: .init(status: status, renewsAt: Self.renewsAt, cancelAtPeriodEnd: false, via: "app_store",
                                           manageUrl: nil))
        }
        let rows: [(name: String, offer: AccountUltraOffer, sessionSaysUltra: Bool, checks: Int)] = [
            ("active", subscribed("active"), false, 1),
            ("trialing", subscribed("trialing"), false, 1),
            ("past_due", subscribed("past_due"), false, 1),
            ("canceled: not live", subscribed("canceled"), false, 0),
            ("a status this build does not know", subscribed("paused"), false, 0),
            ("no status", subscribed(nil), false, 0),
            ("no subscription", Self.salesOpen, false, 0),
            ("the session already says Ultra", subscribed("active"), true, 0),
        ]
        for row in rows {
            world = World()
            world.sessionSaysUltra = row.sessionSaysUltra
            let offerAPI = offers([.success(row.offer)])
            let sessionAPI = try sessions(ultra: [true])
            let model = makeModel()
            await model.settingsAppeared()
            XCTAssertEqual(sessionAPI.checks, row.checks, row.name)
            XCTAssertEqual(offerAPI.fetches, 1 + row.checks, "\(row.name): a check that says Ultra reloads the offer once")
            XCTAssertEqual(world.sessionSaysUltra, row.sessionSaysUltra || row.checks == 1, "\(row.name): Ultra is on")
            XCTAssertEqual(sleeper.durations, [], row.name)
        }

        world = World()
        offers([.success(Self.appStorePlan)])
        try sessions(ultra: [true])
        let model = makeModel()
        await model.settingsAppeared()
        XCTAssertEqual(model.state, Self.appStorePlanState)
    }

    /// "Once per fetched answer", pinned: each answer a Settings appearance fetches prompts at most one session check, and the minute
    /// between fetches is the minute between these checks; an appearance inside the minute fetches nothing and asks nothing; the
    /// foreground never asks for it; the reload that follows a session saying Ultra never prompts one; and an appearance that has already
    /// asked the session (RevenueCat says paid) does not ask again for the answer it then fetches.
    func test_offerWithLiveSubscription_staleSession_neverLoops() async throws {
        // The session stays stale.
        let offerAPI = offers([.success(Self.appStorePlan)])
        let sessionAPI = try sessions(ultra: [false])
        let model = makeModel()
        let start = world.now
        let rows: [(at: TimeInterval, fetches: Int, checks: Int)] = [(0, 1, 1), (30, 1, 1), (59.9, 1, 1), (60, 2, 2), (61, 2, 2)]
        for row in rows {
            world.now = start.addingTimeInterval(row.at)
            await model.settingsAppeared()
            XCTAssertEqual(offerAPI.fetches, row.fetches, "+\(row.at) s")
            XCTAssertEqual(sessionAPI.checks, row.checks, "+\(row.at) s: one check per fetched answer")
        }
        for _ in 0..<3 { await model.appBecameActive() }
        XCTAssertEqual(sessionAPI.checks, 2, "the foreground never asks about a stale answer")

        // The applied answer does not stick here, so a check prompted by the reload after "Ultra" would ask again, and again.
        world = World()
        world.applyPropagates = false
        let reloadAPI = offers([.success(Self.appStorePlan)])
        let looping = try sessions(ultra: [true, false])
        let reloading = makeModel()
        await reloading.settingsAppeared()
        XCTAssertEqual(looping.checks, 1, "one check; the reload it triggers asks nothing")
        XCTAssertEqual(reloadAPI.fetches, 2)

        // RevenueCat says paid, so the appearance asks first; the stale answer it then fetches asks nothing more.
        world = World()
        world.rcUltra = true
        offers([.success(Self.appStorePlan)])
        let once = try sessions(ultra: [false])
        let paid = makeModel()
        await paid.settingsAppeared()
        XCTAssertEqual(once.checks, 1, "one session check per appearance")
        XCTAssertEqual(sleeper.durations, [])
    }

    // MARK: - A failed purchase

    /// A purchase that fails may have failed after the charge. One session check is owed to that account, on its next Settings
    /// appearance or return to the foreground, and is used once. If it finds Ultra, the plan shows and the failure text goes.
    func test_failedPurchase_armsOneSessionCheck() async throws {
        let triggers: [(name: String, run: @MainActor (UltraOfferModel) async -> Void)] = [
            ("the foreground", { await $0.appBecameActive() }),
            ("Settings", { await $0.settingsAppeared() }),
        ]
        for trigger in triggers {
            world = World()
            offers([.success(Self.salesOpen)])
            let sessionAPI = try sessions(ultra: [false])
            let model = makeModel()
            await model.settingsAppeared()
            world.purchaseOutcome = .failed
            await model.buy()
            XCTAssertEqual(sessionAPI.checks, 0, "\(trigger.name): nothing asked at once")
            XCTAssertEqual(model.message, .purchaseFailed, trigger.name)

            await trigger.run(model)
            XCTAssertEqual(sessionAPI.checks, 1, "\(trigger.name): the owed check")
            await trigger.run(model)
            await model.appBecameActive()
            await model.settingsAppeared()
            XCTAssertEqual(sessionAPI.checks, 1, "\(trigger.name): used once")
            XCTAssertEqual(sleeper.durations, [], trigger.name)
        }

        world = World()
        offers([.success(Self.salesOpen), .success(Self.appStorePlan)])
        let sessionAPI = try sessions(ultra: [true])
        let model = makeModel()
        await model.settingsAppeared()
        world.purchaseOutcome = .failed
        await model.buy()
        await model.appBecameActive()
        XCTAssertEqual(sessionAPI.checks, 1)
        XCTAssertEqual(model.state, Self.appStorePlanState, "the charge went through: Ultra is on")
        XCTAssertNil(model.message, "the failure text does not outlive Ultra")
    }

    // MARK: - Buy is Buy

    /// `buy()` starts a purchase only when the active account's state is Buy, whatever the view shows.
    func test_buy_refusesWhenStateIsNotBuy() async throws {
        let rows: [(name: String, offer: AccountUltraOffer?, setUp: (World) -> Void)] = [
            ("no offer", nil, { _ in }),
            ("web-billed Pro", Self.offer(proVia: "stripe"), { _ in }),
            ("a plan", Self.appStorePlan, { _ in }),
            ("price not loaded", Self.salesOpen, { $0.price = nil }),
            ("sales closed", Self.offer(salesOpen: false, sandboxOk: false), { _ in }),
            ("paid, awaiting the server", Self.salesOpen, { $0.rcUltra = true }),
            ("Ultra is on", Self.salesOpen, { $0.sessionSaysUltra = true }),
            ("Mac with unknown channel", Self.salesOpen, { $0.isMac = true; $0.channel = .unknown }),
            ("no active account", Self.salesOpen, { $0.account = nil }),
        ]
        for row in rows {
            world = World()
            row.setUp(world)
            if let offer = row.offer { offers([.success(offer)]) }
            try sessions(ultra: [false])
            let model = makeModel()
            await model.settingsAppeared()
            XCTAssertNotEqual(model.state, .buy, "\(row.name): precondition")
            await model.buy()
            XCTAssertEqual(world.purchases, 0, row.name)
        }
    }

    // MARK: - The yearly plan

    private static let yearly = UltraYearlyPrice(display: "$8.50", savingPercent: 29)

    /// `base` with `appStoreYearlyOpen` set to `open`.
    private static func yearlyOpen(_ open: Bool? = true, base: AccountUltraOffer = offer()) -> AccountUltraOffer {
        var offer = base
        offer.appStoreYearlyOpen = open
        return offer
    }

    /// When the server opens the yearly plan and the yearly product has loaded, Buy offers it, selected by default, and Subscribe buys the
    /// selected plan. Otherwise the offer is monthly only, as before: Subscribe buys monthly whatever was selected, and no yearly price is
    /// given.
    func test_buy_buysTheSelectedPlan_onlyWhenYearlyIsOffered_table() async throws {
        let rows: [(name: String, offer: AccountUltraOffer, yearlyPrice: UltraYearlyPrice?, picks: [UltraPlan], offers: Bool,
                    bought: UltraPlan)] = [
            ("offered: yearly by default", Self.yearlyOpen(), Self.yearly, [], true, .yearly),
            ("offered: monthly picked", Self.yearlyOpen(), Self.yearly, [.monthly], true, .monthly),
            ("offered: monthly, then yearly picked", Self.yearlyOpen(), Self.yearly, [.monthly, .yearly], true, .yearly),
            ("the flag absent", Self.yearlyOpen(nil), Self.yearly, [], false, .monthly),
            ("the flag absent, yearly picked", Self.yearlyOpen(nil), Self.yearly, [.yearly], false, .monthly),
            ("the flag false", Self.yearlyOpen(false), Self.yearly, [], false, .monthly),
            ("no yearly price", Self.yearlyOpen(), nil, [], false, .monthly),
            ("no yearly price, yearly picked", Self.yearlyOpen(), nil, [.yearly], false, .monthly),
        ]
        for row in rows {
            world = World()
            world.yearlyPrice = row.yearlyPrice
            offers([.success(row.offer)])
            try sessions(ultra: [false])
            let model = makeModel()
            await model.settingsAppeared()
            XCTAssertEqual(model.state, .buy, "\(row.name): precondition")
            XCTAssertEqual(model.selectedPlan, .yearly, "\(row.name): yearly is selected until the listener picks")
            for plan in row.picks { model.select(plan) }
            XCTAssertEqual(model.selectedPlan, row.picks.last ?? .yearly, "\(row.name): the pick is kept")
            XCTAssertEqual(model.offersYearly, row.offers, "\(row.name): offersYearly")
            XCTAssertEqual(model.yearlyPrice, row.offers ? Self.yearly : nil, "\(row.name): a yearly price only when yearly is offered")
            XCTAssertEqual(model.planToBuy, row.bought, "\(row.name): planToBuy")
            await model.buy()
            XCTAssertEqual(world.boughtPlans, [row.bought], "\(row.name): the plan bought")
        }
    }

    /// The yearly plan is part of Buy only: an account that does not see Buy is never offered it, whatever the flag and the yearly price
    /// say, so nothing yearly is shown and nothing yearly can be bought.
    func test_offersYearly_isFalse_whenTheStateIsNotBuy() async throws {
        let rows: [(name: String, offer: AccountUltraOffer, setUp: (World) -> Void)] = [
            ("no active account", Self.yearlyOpen(), { $0.account = nil }),
            ("a TestFlight build the sandbox is closed to", Self.yearlyOpen(base: Self.offer(sandboxOk: false)), { $0.channel = .testFlight }),
            ("the monthly price not loaded", Self.yearlyOpen(), { $0.price = nil }),
            ("paid, awaiting the server", Self.yearlyOpen(), { $0.rcUltra = true }),
            ("Ultra is on", Self.yearlyOpen(), { $0.sessionSaysUltra = true }),
            ("web-billed Pro", Self.yearlyOpen(base: Self.offer(proVia: "stripe")), { _ in }),
            ("an App Store plan", Self.yearlyOpen(base: Self.appStorePlan), { _ in }),
        ]
        for row in rows {
            world = World()
            world.yearlyPrice = Self.yearly
            row.setUp(world)
            offers([.success(row.offer)])
            try sessions(ultra: [false])
            let model = makeModel()
            await model.settingsAppeared()
            XCTAssertNotEqual(model.state, .buy, "\(row.name): precondition")
            XCTAssertFalse(model.offersYearly, row.name)
            XCTAssertNil(model.yearlyPrice, row.name)
            XCTAssertEqual(model.planToBuy, .monthly, row.name)
        }
    }

    // MARK: - The server alone turns Ultra on

    /// Words that would let the model turn Ultra on by itself: RevenueCat's verdict, or writing an Ultra flag directly.
    private static let forbiddenTokens = ["applyRevenueCatEntitlement", "ultraAdvisory", "revokeUltraAdvisory",
                                          "advisoryDidChange", "onUltraAdvisoryChanged", "UltraStore"]
    /// An assignment to anything named like an Ultra flag (`ultra = `, `isUltra = `, `sessionSaysUltra = `), never `==`.
    private static let flagAssignment = try? NSRegularExpression(pattern: #"\b(isUltra|ultra|sessionSaysUltra)\s*=(?!=)"#)

    private static func turnsUltraOn(_ source: String) -> [String] {
        var hits = forbiddenTokens.filter { source.contains($0) }
        if let flagAssignment, let match = flagAssignment.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
           let range = Range(match.range, in: source) {
            hits.append(String(source[range]))
        }
        return hits
    }

    func test_model_neverTurnsUltraOnItself() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/State/UltraOfferModel.swift")
        let source = try String(contentsOf: path, encoding: .utf8)
        XCTAssertTrue(source.contains("final class UltraOfferModel"), "scanned the right file")
        XCTAssertEqual(Self.turnsUltraOn(source), [])
    }

    func test_scanner_flagsEveryWayToTurnUltraOn() {
        XCTAssertNotNil(Self.flagAssignment)
        let planted = [
            "subscriptions.applyRevenueCatEntitlement(isActive: true)",
            "manager.ultraAdvisory = true",
            "store.advisoryDidChange(isUltra: true, account: nil)",
            "isUltra = true",
            "world.sessionSaysUltra=true",
            // RevenueCat's entitlement written into an Ultra flag is turning Ultra on, and is caught.
            "sessionSaysUltra = dependencies.rcHasUltraEntitlement()",
            "isUltra = rcHasUltraEntitlement",
        ]
        for line in planted {
            XCTAssertFalse(Self.turnsUltraOn(line).isEmpty, line)
        }
        XCTAssertEqual(Self.turnsUltraOn("until: { $0.isUltra }\nif sessionSaysUltra == true {}"), [])
        // Allowed: reading RevenueCat's entitlement to show "being confirmed" and to ask the server. It is a way to show confirming, not a
        // way to turn Ultra on: the state it feeds is `purchaseInFlight`, which the policy ignores once the session says Ultra.
        XCTAssertEqual(Self.turnsUltraOn("dependencies.rcHasUltraEntitlement() && !dependencies.sessionSaysUltra()"), [])
        XCTAssertEqual(Self.turnsUltraOn("purchaseInFlight: paidAwaitingServer() ? .confirming(waitingForApproval: false) : nil"), [])
    }
}

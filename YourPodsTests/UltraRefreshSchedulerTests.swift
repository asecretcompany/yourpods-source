import XCTest
@testable import YourPods

/// `UltraRefreshScheduler` with no clock. The sleeper is the test's own (`ManualSleeper`), every
/// wait the scheduler asks for is recorded, and a wait ends only when the test releases it or the scheduler cancels it.
/// The store the scheduler reads is a real `UltraStore` over a fake `UltraAPI`; its own scheduler is inert, so the only
/// asks counted here are the ones `scheduler` makes through its `refresh` closure.
@MainActor
final class UltraRefreshSchedulerTests: XCTestCase {

    private let account = "me@example.com"
    private let epoch0 = Date(timeIntervalSince1970: 1_800_000_000)

    private var sleeper: ManualSleeper!
    private var scheduler: UltraRefreshScheduler!
    private var store: UltraStore!
    private var api: FakeUltraAPI!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var connected = true
    private var asks = 0
    private var suiteNames: [String] = []

    // MARK: - The loop

    func test_start_asksAtOnce_thenWaitsTheIdlePace() async throws {
        try await attachStore()

        scheduler.start()

        let waiting = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(waiting, "start() never reached its first wait")
        XCTAssertEqual(asks, 1, "start() asks before it waits")
        XCTAssertEqual(sleeper.requested, [.seconds(300)], "nothing is processing, so the wait is the 300 s idle pace")
    }

    func test_whenTheWaitEnds_asksAgain_andWaitsAgain() async throws {
        try await attachStore()
        scheduler.start()
        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "precondition: the first wait never started")

        sleeper.release()

        let second = await settle(sleeper.requested.count == 2)
        XCTAssertTrue(second, "the loop stopped after its first wait")
        XCTAssertEqual(asks, 2, "each tick asks once")
        XCTAssertEqual(sleeper.requested, [.seconds(300), .seconds(300)])
    }

    func test_kick_asksAtOnce_andReplacesTheWait() async throws {
        try await attachStore()
        scheduler.start()
        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "precondition: the first wait never started")

        scheduler.kick()

        let kicked = await settle(sleeper.requested.count == 2 && sleeper.cancelledCount == 1)
        XCTAssertTrue(kicked, "kick() did not cancel the parked wait and start another")
        XCTAssertEqual(asks, 2, "kick() asks at once")
        XCTAssertEqual(sleeper.parkedCount, 1, "one wait is parked: the new one")
    }

    func test_manyKicks_leaveOneTask() async throws {
        try await attachStore()
        scheduler.start()
        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "precondition: the first wait never started")

        for _ in 0..<3 { scheduler.kick() }

        let settled = await settle(sleeper.requested.count == 2 && sleeper.cancelledCount == 1)
        XCTAssertTrue(settled, "the kicks did not settle on one new wait")
        await drain()
        XCTAssertEqual(asks, 2, "the first tick, and one ask for the three kicks: a kick cancelled before it ran asks nothing")
        XCTAssertEqual(sleeper.requested.count, 2)
        XCTAssertEqual(sleeper.parkedCount, 1, "one task at a time")
    }

    func test_stop_cancelsTheWait_andNothingAsksAgain() async throws {
        try await attachStore()
        scheduler.start()
        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "precondition: the first wait never started")

        scheduler.stop()

        let cancelled = await settle(sleeper.cancelledCount == 1)
        XCTAssertTrue(cancelled, "stop() did not cancel the parked wait")
        XCTAssertFalse(scheduler.isRunning)
        sleeper.release()
        await drain()
        XCTAssertEqual(asks, 1, "nothing asks after stop()")
        XCTAssertEqual(sleeper.requested.count, 1, "no wait is requested after stop()")
    }

    /// A default sleeper that returned at once would make the loop ask again and again. The default is
    /// `Task.sleep(for:)`: this proves it waits, without waiting (the test ends by stopping the scheduler).
    func test_defaultSleeper_waitsRatherThanSpinning() async throws {
        try await attachStore()
        let real = UltraRefreshScheduler()
        real.store = store
        real.refresh = { [unowned self] in self.asks += 1 }

        real.start()

        let asked = await settle(asks == 1)
        XCTAssertTrue(asked, "start() with the default sleeper never asked")
        await drain()
        XCTAssertEqual(asks, 1, "a default sleeper that returns at once would have asked again")
        real.stop()
    }

    // MARK: - Foreground and running

    func test_setForegroundFalse_cancelsTheWait_andNoAskHappens() async throws {
        try await attachStore()
        scheduler.start()
        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "precondition: the first wait never started")

        scheduler.setForeground(false)

        let cancelled = await settle(sleeper.cancelledCount == 1)
        XCTAssertTrue(cancelled, "backgrounding did not cancel the parked wait")
        XCTAssertFalse(scheduler.isForeground)
        sleeper.release()
        await drain()
        XCTAssertEqual(asks, 1, "nothing asks while backgrounded")
        XCTAssertEqual(sleeper.requested.count, 1, "no wait is requested while backgrounded")

        scheduler.kick()
        await drain()
        XCTAssertEqual(asks, 1, "a kick while backgrounded asks nothing")
        XCTAssertEqual(sleeper.requested.count, 1)
    }

    func test_setForegroundTrue_asksAtOnce() async throws {
        try await attachStore()
        scheduler.start()
        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "precondition: the first wait never started")
        scheduler.setForeground(false)
        let cancelled = await settle(sleeper.cancelledCount == 1)
        XCTAssertTrue(cancelled, "precondition: backgrounding did not cancel")

        scheduler.setForeground(true)

        let asked = await settle(sleeper.requested.count == 2)
        XCTAssertTrue(asked, "foregrounding did not start a new wait")
        XCTAssertEqual(asks, 2, "foregrounding asks at once")
        XCTAssertTrue(scheduler.isForeground)
    }

    func test_start_whileBackgrounded_waitsForTheForeground() async throws {
        try await attachStore()
        scheduler.setForeground(false)

        scheduler.start()
        await drain()

        XCTAssertTrue(scheduler.isRunning, "start() records that Ultra is enabled even while backgrounded")
        XCTAssertEqual(asks, 0, "nothing asks while backgrounded")
        XCTAssertTrue(sleeper.requested.isEmpty)

        scheduler.setForeground(true)

        let asked = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(asked, "foregrounding a running scheduler did not start the loop")
        XCTAssertEqual(asks, 1)
    }

    /// Passes against the unguarded loop too: it pins that `kick()` keeps its `isRunning` guard, which `setForeground(true)` relies on.
    func test_setForegroundTrue_whenNotRunning_asksNothing() async throws {
        try await attachStore()
        scheduler.setForeground(false)

        scheduler.setForeground(true)
        await drain()

        XCTAssertFalse(scheduler.isRunning)
        XCTAssertEqual(asks, 0, "a scheduler that was never started asks nothing on foreground")
        XCTAssertTrue(sleeper.requested.isEmpty)
    }

    func test_kick_afterStop_asksNothing() async throws {
        try await attachStore()
        scheduler.start()
        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "precondition: the first wait never started")
        scheduler.stop()
        let cancelled = await settle(sleeper.cancelledCount == 1)
        XCTAssertTrue(cancelled, "precondition: stop() did not cancel")

        scheduler.kick()
        await drain()

        XCTAssertEqual(asks, 1, "a stopped scheduler asks nothing on a kick")
        XCTAssertEqual(sleeper.requested.count, 1)
    }

    // MARK: - refreshNow(): an awaitable ask for a pull-to-refresh

    func test_refreshNow_asksOnceAwaited_thenRearmsTheCadenceWithoutAskingAgain() async throws {
        try await attachStore()
        scheduler.start()
        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "precondition: the first wait never started")
        XCTAssertEqual(asks, 1)

        await scheduler.refreshNow()

        XCTAssertEqual(asks, 2, "exactly one read for the pull, finished by the time refreshNow returns")
        let rearmed = await settle(sleeper.requested.count == 2 && sleeper.cancelledCount == 1)
        XCTAssertTrue(rearmed, "the parked wait was not replaced by a new cadence")
        await drain()
        XCTAssertEqual(asks, 2, "re-arming waits first: it does not ask a second time")
        XCTAssertEqual(sleeper.parkedCount, 1, "one wait is parked: one task at a time")
        sleeper.release()
        let next = await settle(asks == 3)
        XCTAssertTrue(next, "the re-armed cadence asks when its wait ends")
    }

    func test_refreshNow_whenAGuardFires_readsNothing_andLeavesTheCadenceAlone() async throws {
        try await attachStore()
        scheduler.start()
        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "precondition: the first wait never started")
        connected = false

        await scheduler.refreshNow()
        await drain()

        XCTAssertEqual(asks, 1, "offline: no read")
        XCTAssertEqual(sleeper.requested.count, 1, "and no new wait")
        XCTAssertEqual(sleeper.cancelledCount, 0, "the parked wait is left as it was")

        scheduler.stop()
        let cancelled = await settle(sleeper.cancelledCount == 1)
        XCTAssertTrue(cancelled)
        connected = true
        await scheduler.refreshNow()
        XCTAssertEqual(asks, 1, "a stopped scheduler reads nothing")
    }

    func test_refreshNow_whenRateLimited_readsNothing() async throws {
        try await attachStore()
        scheduler.start()
        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "precondition: the first wait never started")
        store.handle(YourPodsProError.rateLimited(retryAfterSec: 60), startedIn: store.epoch)
        XCTAssertTrue(store.isRateLimited, "precondition: the 429 did not rate limit the store")

        await scheduler.refreshNow()
        await drain()

        XCTAssertEqual(asks, 1, "a pull cannot extend a 429 storm")
        XCTAssertEqual(sleeper.requested.count, 1)
        XCTAssertEqual(sleeper.cancelledCount, 0)
    }

    /// A kick that lands while a pull is awaiting its read starts its own read and its own cadence. The pull must not re-arm over it: that
    /// would cancel the kick's read (an account switch's first read among them) and restart the cadence at the full pace.
    func test_EDGE_aKickDuringAPull_keepsItsRead_andThePullLeavesTheKicksCadence() async throws {
        try await attachStore()
        let gate = SuspendedAsks()
        scheduler.refresh = { await gate.ask() }
        scheduler.start()
        let first = await settle(gate.started == 1)
        XCTAssertTrue(first, "precondition: the first ask never started")
        gate.release(0)
        let parked = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(parked, "precondition: the first wait never started")

        let pull = Task { await scheduler.refreshNow() }
        let pulling = await settle(gate.started == 2)
        XCTAssertTrue(pulling, "the pull never started its read")
        scheduler.kick()
        let kicked = await settle(gate.started == 3)
        XCTAssertTrue(kicked, "the kick never started its read")

        gate.release(1)
        await pull.value
        await drain()
        XCTAssertEqual(gate.cancelled(2), nil, "the kick's read is still in flight: the pull did not cancel it")
        XCTAssertEqual(sleeper.cancelledCount, 1, "only the wait the kick replaced was cancelled; the pull re-armed nothing")

        gate.release(2)
        let waiting = await settle(sleeper.requested.count == 2)
        XCTAssertTrue(waiting, "the kick's cadence never reached its wait")
        await drain()
        XCTAssertEqual(gate.cancelled(1), false)
        XCTAssertEqual(gate.cancelled(2), false, "the kick's read completed uncancelled")
        XCTAssertEqual(gate.started, 3, "three reads in all: the first tick, the pull and the kick")
        XCTAssertEqual(sleeper.cancelledCount, 1)
        XCTAssertEqual(sleeper.parkedCount, 1, "one cadence")
    }

    // MARK: - Who is asked

    func test_nilStore_makesEveryAskANoOp_butKeepsTheCadence() async {
        // No store attached: `scheduler.store` is nil.
        scheduler.start()

        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "the loop did not tick without a store")
        XCTAssertEqual(asks, 0, "with no store an ask is a no-op")

        sleeper.release()
        let second = await settle(sleeper.requested.count == 2)
        XCTAssertTrue(second, "the loop stopped ticking without a store")
        XCTAssertEqual(asks, 0)
        XCTAssertEqual(sleeper.requested, [.seconds(300), .seconds(300)], "the cadence continues")
    }

    func test_aStoreThatIsNotEnabled_isNotAsked() async throws {
        try await attachStore(enabled: false)
        XCTAssertFalse(store.isEnabled, "precondition: the harness enabled the store")

        scheduler.start()

        let waiting = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(waiting, "the loop did not tick")
        XCTAssertEqual(asks, 0, "a store that is not enabled is not asked")
        XCTAssertEqual(sleeper.requested, [.seconds(300)])
    }

    func test_offlineTick_asksNothing_butKeepsTheCadence() async throws {
        try await attachStore()
        connected = false

        scheduler.start()

        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "the loop did not tick while offline")
        XCTAssertEqual(asks, 0, "an offline tick asks nothing")

        sleeper.release()
        let second = await settle(sleeper.requested.count == 2)
        XCTAssertTrue(second, "the cadence stopped while offline")
        XCTAssertEqual(asks, 0)

        connected = true
        sleeper.release()
        let third = await settle(sleeper.requested.count == 3)
        XCTAssertTrue(third, "the cadence stopped after connectivity returned")
        XCTAssertEqual(asks, 1, "the first tick that finds the app online asks")
        XCTAssertEqual(sleeper.requested, [.seconds(300), .seconds(300), .seconds(300)])
    }

    /// A store that is rate limited is not asked, so a kick cannot extend a 429 storm.
    func test_aRateLimitedStore_isNotAsked_untilTheLimitHasPassed() async throws {
        try await attachStore()
        store.handle(YourPodsProError.rateLimited(retryAfterSec: 60), startedIn: store.epoch)
        XCTAssertTrue(store.isRateLimited, "precondition: the 429 did not rate limit the store")

        scheduler.start()

        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "the loop did not tick while rate limited")
        XCTAssertEqual(asks, 0, "a rate-limited store is not asked")
        XCTAssertEqual(sleeper.requested, [.seconds(300)], "the idle pace already outlasts a 60 s limit")

        clock = clock.addingTimeInterval(61)
        sleeper.release()
        let second = await settle(sleeper.requested.count == 2)
        XCTAssertTrue(second, "the loop stopped after the limit")
        XCTAssertEqual(asks, 1, "asked once the limit has passed")
    }

    /// The store owns the scheduler; the scheduler must not own the store back.
    func test_theStoreIsHeldWeakly() async throws {
        try await attachStore()
        XCTAssertNotNil(scheduler.store, "precondition")

        store = nil
        api = nil

        XCTAssertNil(scheduler.store, "the scheduler retained its store")
    }

    // MARK: - Pace

    func test_processingPace_followsRetryAfter_withinTheClamp() async throws {
        let rows: [(retryAfterSec: Int?, expected: Int)] = [
            (nil, 15), (3, 5), (5, 5), (15, 15), (20, 20), (300, 300), (900, 300),
        ]
        for row in rows {
            asks = 0
            (scheduler, sleeper) = makeScheduler()
            try await attachStore(processing: true, retryAfterSec: row.retryAfterSec)
            XCTAssertEqual(store.pollAfterSec, row.retryAfterSec, "precondition: the store adopts the Retry-After")

            scheduler.start()

            let waiting = await settle(sleeper.requested.count == 1)
            XCTAssertTrue(waiting, "no wait for Retry-After \(String(describing: row.retryAfterSec))")
            XCTAssertEqual(sleeper.requested, [.seconds(row.expected)], "Retry-After \(String(describing: row.retryAfterSec))")
            scheduler.stop()
        }
    }

    func test_paceReturnsToIdle_whenNothingIsProcessingAnymore() async throws {
        try await attachStore(processing: true)
        scheduler.start()
        let first = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(first, "precondition: the first wait never started")
        XCTAssertEqual(sleeper.requested, [.seconds(15)], "precondition: processing and no Retry-After is 15 s")

        let idle = try Self.requestsAnswer(processing: false, retryAfterSec: nil)
        await api.script(requests: idle)
        await store.refresh()
        sleeper.release()

        let second = await settle(sleeper.requested.count == 2)
        XCTAssertTrue(second, "the loop stopped")
        XCTAssertEqual(sleeper.requested, [.seconds(15), .seconds(300)], "the scheduler reads the store afresh on every tick")
    }

    func test_rateLimit_raisesTheWait_toTheWholeSecondsLeft() async throws {
        let rows: [(limitSec: Int, elapsed: TimeInterval, expected: Int, why: String)] = [
            (60, 0, 60, "60 s left beats the 15 s processing pace"),
            (5, 0, 15, "5 s left is under the pace: unchanged"),
            (900, 0, 900, "a server-named wait has no ceiling: 900 is above the 300 clamp"),
            (60, 0.5, 60, "59.5 s left rounds up to 60"),
            (60, 30.2, 30, "29.8 s left rounds up to 30"),
        ]
        for row in rows {
            asks = 0
            clock = epoch0
            (scheduler, sleeper) = makeScheduler()
            try await attachStore(processing: true)
            store.handle(YourPodsProError.rateLimited(retryAfterSec: row.limitSec), startedIn: store.epoch)
            clock = epoch0.addingTimeInterval(row.elapsed)

            scheduler.start()

            let waiting = await settle(sleeper.requested.count == 1)
            XCTAssertTrue(waiting, "no wait for: \(row.why)")
            XCTAssertEqual(sleeper.requested, [.seconds(row.expected)], row.why)
            scheduler.stop()
        }
    }

    /// The wait is converted to whole seconds; a limit too long for an `Int` must not trap the conversion.
    func test_EDGE_aRateLimitOfAnyLength_doesNotTrap() async throws {
        try await attachStore(processing: true)
        store.handle(YourPodsProError.rateLimited(retryAfterSec: Int.max), startedIn: store.epoch)

        scheduler.start()

        let waiting = await settle(sleeper.requested.count == 1)
        XCTAssertTrue(waiting, "the loop did not tick")
        let wait = try XCTUnwrap(sleeper.requested.first)
        XCTAssertGreaterThan(wait, .seconds(300), "an endless rate limit must outlast the idle pace")
    }

    // MARK: - Cancellation

    /// `UltraStore.handle` on an Ultra 402 calls `disable()`, which calls `scheduler.stop()`, from inside the ask.
    /// The loop must then end, not request another wait.
    func test_aCancellationDuringTheAsk_endsTheLoop_withoutAnotherWait() async throws {
        try await attachStore()
        scheduler.refresh = { [unowned self] in
            self.asks += 1
            self.scheduler.stop()
        }

        scheduler.start()
        await drain()

        XCTAssertEqual(asks, 1, "the ask ran once")
        XCTAssertTrue(sleeper.requested.isEmpty, "a loop cancelled during its ask requested another wait: \(sleeper.requested)")
        XCTAssertFalse(scheduler.isRunning)
    }

    // MARK: - An ask in flight

    /// `UltraStore` relies on this: a `kick()` supersedes the loop, so the ask it interrupts runs inside the cancelled task
    /// and sees the cancellation (`UltraStore.refresh()` then drops that round instead of adopting it out of order). The
    /// superseded loop must also park no wait, or two cadences would run. An ask run in an unstructured `Task`, or a kick
    /// that no longer cancelled the loop, fails this. Backgrounding then foregrounding supersedes the same way.
    func test_aSupersedingKick_cancelsTheSuspendedAsk_andTheSupersededLoopParksNoWait() async throws {
        enum Supersede { case kick, backgroundThenForeground }
        let rows: [(name: String, how: Supersede)] = [
            ("kick()", .kick),
            ("setForeground(false) then setForeground(true)", .backgroundThenForeground),
        ]
        for row in rows {
            (scheduler, sleeper) = makeScheduler()
            try await attachStore()
            let gate = SuspendedAsks()
            scheduler.refresh = { await gate.ask() }

            scheduler.start()
            let first = await settle(gate.parkedCount == 1)
            XCTAssertTrue(first, "\(row.name): the first ask never parked")

            switch row.how {
            case .kick:
                scheduler.kick()
            case .backgroundThenForeground:
                scheduler.setForeground(false)
                scheduler.setForeground(true)
            }
            let second = await settle(gate.parkedCount == 2)
            XCTAssertTrue(second, "\(row.name): the superseding ask never parked")
            XCTAssertTrue(sleeper.requested.isEmpty, "\(row.name): no wait while both asks are in flight: \(sleeper.requested)")

            gate.release(0)
            let resumed = await settle(gate.cancelled(0) != nil)
            XCTAssertTrue(resumed, "\(row.name): the superseded ask never resumed")
            XCTAssertEqual(gate.cancelled(0), true, "\(row.name): the superseded ask did not see its cancellation")
            await drain()
            XCTAssertTrue(sleeper.requested.isEmpty, "\(row.name): the superseded loop requested a wait: \(sleeper.requested)")

            gate.release(1)
            let waiting = await settle(sleeper.requested.count == 1)
            XCTAssertTrue(waiting, "\(row.name): the live loop never reached its wait")
            await drain()
            XCTAssertEqual(gate.cancelled(1), false, "\(row.name): the superseding ask was cancelled")
            XCTAssertEqual(gate.started, 2, "\(row.name): exactly two asks were made")
            XCTAssertEqual(sleeper.requested, [.seconds(300)], "\(row.name): one wait, at the idle pace")
            XCTAssertEqual(sleeper.parkedCount, 1, "\(row.name): exactly one wait is parked")
            scheduler.stop()
        }
    }

    // MARK: - Harness

    override func setUp() async throws {
        try await super.setUp()
        clock = epoch0
        connected = true
        asks = 0
        (scheduler, sleeper) = makeScheduler()
    }

    override func tearDown() async throws {
        scheduler?.stop()
        scheduler = nil
        sleeper = nil
        store = nil
        api = nil
        for name in suiteNames { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        suiteNames = []
        try await super.tearDown()
    }

    /// A scheduler over its own manual sleeper and this test's clock, whose ask is a count.
    private func makeScheduler() -> (UltraRefreshScheduler, ManualSleeper) {
        let sleeper = ManualSleeper()
        let scheduler = UltraRefreshScheduler(sleep: { try await sleeper.sleep($0) }, now: { [unowned self] in self.clock })
        scheduler.refresh = { [unowned self] in self.asks += 1 }
        return (scheduler, sleeper)
    }

    /// Builds the real store the scheduler reads (enabled unless told otherwise, with the answers of `refresh()` adopted)
    /// and attaches it. `processing` picks the fixture's processing request or its three settled ones.
    private func attachStore(enabled: Bool = true, processing: Bool = false, retryAfterSec: Int? = nil) async throws {
        let api = FakeUltraAPI(
            requests: try Self.requestsAnswer(processing: processing, retryAfterSec: retryAfterSec),
            credits: try JSONDecoder().decode(UltraCredits.self, from: UltraFixtures.data("ultra-credits-response")))
        let suite = "UltraRefreshSchedulerTests.\(UUID().uuidString)"
        suiteNames.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = UltraStore(
            api: { api },
            library: { [] },
            isConnected: { [unowned self] in self.connected },
            settingsManager: SettingsManager(defaults: defaults),
            subscriptionManager: SubscriptionManager(),
            scheduler: UltraRefreshScheduler(sleep: { _ in throw CancellationError() }),
            defaults: defaults,
            now: { [unowned self] in self.clock })
        if enabled {
            store.advisoryDidChange(isUltra: true, account: account)
            store.accountDidChange(to: account)
            XCTAssertTrue(store.isEnabled, "the harness failed to enable the store")
            await store.refresh()
        }
        self.api = api
        self.store = store
        scheduler.store = store
    }

    private static func requestsAnswer(processing: Bool, retryAfterSec: Int?) throws -> UltraRequestsAnswer {
        let fixture = try JSONDecoder().decode(UltraRequestsAnswer.self, from: UltraFixtures.data("ultra-requests-response"))
        let kept = fixture.requests.filter { ($0.state == .processing) == processing }
        XCTAssertFalse(kept.isEmpty, "ultra-requests-response.json has no request with processing == \(processing)")
        return UltraRequestsAnswer(requests: kept, timestamp: fixture.timestamp, retryAfterSec: retryAfterSec)
    }

    /// Lets the main actor run (the scheduler's task, the sleeper's hops) until `condition` holds. Bounded by a number of
    /// turns, not a time, so a missing behaviour fails the caller's assertion instead of hanging the run.
    private func settle(_ condition: @autoclosure () -> Bool) async -> Bool {
        for _ in 0..<5_000 {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    /// Lets everything already runnable run, so a behaviour that must NOT happen has had its chance.
    private func drain() async {
        for _ in 0..<200 { await Task.yield() }
    }
}

// MARK: - Test doubles

/// The scheduler's sleeper, driven by the test: records each wait it is asked for, parks until released or cancelled.
/// On the main actor, so yielding the main actor is enough to let the scheduler's task run.
@MainActor
private final class ManualSleeper {
    private(set) var requested: [Duration] = []
    private(set) var cancelledCount = 0
    private var parked: [Int: CheckedContinuation<Void, Error>] = [:]
    private var nextID = 0

    var parkedCount: Int { parked.count }

    func sleep(_ duration: Duration) async throws {
        requested.append(duration)
        let id = nextID
        nextID += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    // Cancelled before it could park: end it here, so no continuation is orphaned.
                    cancelledCount += 1
                    continuation.resume(throwing: CancellationError())
                } else {
                    parked[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    /// Ends every parked wait normally, as if its time had passed.
    func release() {
        let waiting = parked
        parked = [:]
        for continuation in waiting.values { continuation.resume() }
    }

    private func cancel(_ id: Int) {
        guard let continuation = parked.removeValue(forKey: id) else { return }
        cancelledCount += 1
        continuation.resume(throwing: CancellationError())
    }
}

/// An ask the test controls: each call parks until the test releases it, then records whether the task it ran in was
/// cancelled by then. On the main actor, so yielding the main actor is enough to let the scheduler's task run.
@MainActor
private final class SuspendedAsks {
    /// Per ask, in the order the asks began: nil until that ask resumes, then `Task.isCancelled` at that moment.
    private var cancelledWhenResumed: [Bool?] = []
    private var parked: [Int: CheckedContinuation<Void, Never>] = [:]

    var parkedCount: Int { parked.count }
    var started: Int { cancelledWhenResumed.count }

    func cancelled(_ index: Int) -> Bool? {
        cancelledWhenResumed.indices.contains(index) ? cancelledWhenResumed[index] : nil
    }

    func ask() async {
        let index = cancelledWhenResumed.count
        cancelledWhenResumed.append(nil)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            parked[index] = continuation
        }
        cancelledWhenResumed[index] = Task.isCancelled
    }

    func release(_ index: Int) {
        parked.removeValue(forKey: index)?.resume()
    }
}

/// The three reads `UltraStore.refresh()` makes, with a scripted `requests(limit:)`; every other route is unscripted.
/// A private actor per test file is the repo's convention for fakes.
private actor FakeUltraAPI: UltraAPI {
    struct Unscripted: Error {}

    private var requestsAnswer: UltraRequestsAnswer
    private let creditsAnswer: UltraCredits

    init(requests: UltraRequestsAnswer, credits: UltraCredits) {
        requestsAnswer = requests
        creditsAnswer = credits
    }

    /// The next `requests(limit:)` answers with `answer`.
    func script(requests answer: UltraRequestsAnswer) { requestsAnswer = answer }

    func requests(limit: Int) async throws -> UltraRequestsAnswer { requestsAnswer }
    func credits() async throws -> UltraCredits { creditsAnswer }
    func follows() async throws -> [UltraFollow] { [] }

    func unlock(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer { throw Unscripted() }
    func feedEpisodes(feedUrl: String) async throws -> UltraFeedEpisodes { throw Unscripted() }
    func episode(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer? { throw Unscripted() }
    func follow(feedUrl: String) async throws -> UltraFollow { throw Unscripted() }
    func unfollow(feedUrl: String) async throws -> Bool { throw Unscripted() }
    func clipPlayed(clipId: String, at: Date) async throws { throw Unscripted() }
    func showcase() async throws -> [UltraShowcaseFeed] { throw Unscripted() }
}

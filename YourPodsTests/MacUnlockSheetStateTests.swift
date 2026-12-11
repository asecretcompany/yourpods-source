import Observation
import os
import XCTest
@testable import YourPods

@MainActor
final class MacUnlockSheetStateTests: XCTestCase {
    func test_offer_nilAndFailure_areDistinct_andNeverManufacturePriceOrAccess() async {
        for (offer, fails, expected) in [(MacUnlockOffer(displayPrice: "€ 0,60"), false, MacUnlockSheetState.Phase.ready(MacUnlockOffer(displayPrice: "€ 0,60"))),
                                         (nil, false, .unavailable), (nil, true, .failed)] {
            let fake = MacUnlockUIFake(); fake.offer = offer; fake.offerFails = fails
            let state = MacUnlockSheetState(purchases: fake)
            await state.load()
            XCTAssertEqual(state.phase, expected)
            XCTAssertEqual(state.canBuy, offer != nil)
            XCTAssertTrue(state.canRestore)
            XCTAssertFalse(fake.macUnlocked)
        }
    }

    func test_purchaseOutcomeTable_pendingAndCancellationNeverUnlock() async {
        for (outcome, expected) in [(MacUnlockPurchaseOutcome.pending, MacUnlockSheetState.Phase.pending),
                                     (.cancelled, .cancelled), (.unavailable, .unavailable),
                                     (.failed("private UID/SKU/receipt"), .failed), (.unlocked, .unlocked)] {
            let fake = MacUnlockUIFake(); fake.purchaseOutcome = outcome
            let state = MacUnlockSheetState(purchases: fake)
            await state.load(); await state.buy()
            XCTAssertEqual(state.phase, expected)
            XCTAssertEqual(fake.macUnlocked, outcome == .unlocked)
            if outcome == .pending { XCTAssertFalse(state.canBuy); XCTAssertFalse(state.canRestore); XCTAssertFalse(state.canRetry) }
        }
    }

    func test_restoreOutcomeTable_isMacOnly_andFailuresRetainExistingAccess() async {
        for owned in [false, true] {
            for (outcome, expected) in [(MacUnlockRestoreOutcome.restored, MacUnlockSheetState.Phase.restored),
                                        (.noPurchase, .restoreNoPurchase), (.failed("private transaction"), .failed)] {
                let fake = MacUnlockUIFake(); fake.macUnlocked = owned; fake.restoreOutcome = outcome
                let state = MacUnlockSheetState(purchases: fake)
                await state.restore()
                XCTAssertEqual(state.phase, expected)
                XCTAssertEqual(fake.macUnlocked, owned || outcome == .restored)
            }
        }
    }

    func test_duplicateActions_areRejectedWhileOperationIsHeld() async {
        for action in ["load", "buy", "restore"] {
            let fake = MacUnlockUIFake(); let state = MacUnlockSheetState(purchases: fake)
            if action != "load" { await state.load() }
            let entered = expectation(description: "entered \(action)")
            fake.onEnter = { entered.fulfill() }; fake.holds = true
            let work = Task {
                switch action { case "load": await state.load(); case "buy": await state.buy(); default: await state.restore() }
            }
            await fulfillment(of: [entered], timeout: 1)
            XCTAssertFalse(state.canBuy); XCTAssertFalse(state.canRestore); XCTAssertFalse(state.canRetry)
            await state.load(); await state.buy(); await state.restore()
            XCTAssertEqual(fake.offerCalls, 1)
            XCTAssertEqual(fake.purchaseCalls, action == "buy" ? 1 : 0)
            XCTAssertEqual(fake.restoreCalls, action == "restore" ? 1 : 0)
            fake.release(); await work.value
        }
    }

    func test_ownedEntry_isIdle_hasRestore_andRefundDoesNotLeaveActiveStatus() async {
        let fake = MacUnlockUIFake(); fake.macUnlocked = true
        let state = MacUnlockSheetState(purchases: fake)
        await state.load()
        XCTAssertEqual(state.phase, .unlocked)
        XCTAssertFalse(state.completionRequested, "explicit owned entry waits for Done or an actual restore")
        XCTAssertTrue(state.canRestore); XCTAssertFalse(state.canBuy)
        XCTAssertEqual(fake.offerCalls, 0); XCTAssertEqual(fake.restoreCalls, 0)
        fake.macUnlocked = false; state.reconcileOwnership()
        XCTAssertFalse(state.isOwned)
        XCTAssertEqual(state.phase, .unavailable, "no fabricated price after a live refund")
    }

    func test_successCompletesOnlyWithActualOwnership_andRestoreIsTruthfulForCachedBuyer() async {
        let fake = MacUnlockUIFake(); fake.grantsOnSuccess = false; fake.purchaseOutcome = .unlocked
        let state = MacUnlockSheetState(purchases: fake)
        await state.load(); await state.buy()
        XCTAssertEqual(state.phase, .failed); XCTAssertFalse(state.completionRequested)
        fake.macUnlocked = true; fake.restoreOutcome = .noPurchase
        await state.restore()
        XCTAssertEqual(state.phase, .restoreNoPurchase); XCTAssertTrue(state.isOwned)
        XCTAssertFalse(state.completionRequested)
        fake.restoreOutcome = .restored
        await state.restore()
        XCTAssertEqual(state.phase, .restored); XCTAssertTrue(state.completionRequested)
    }

    func test_ownershipGrantedWhileHeld_drainsAfterEveryOutcome_andRepeatedReconciliationDoesNotCompleteAgain() async {
        let cases: [(String, (MacUnlockUIFake) -> Void, MacUnlockSheetState.Phase)] = [
            ("load", { _ in }, .unlocked),
            ("load", { $0.offer = nil }, .unlocked),
            ("load", { $0.offerFails = true }, .unlocked),
            ("buy", { $0.purchaseOutcome = .pending }, .unlocked),
            ("buy", { $0.purchaseOutcome = .cancelled }, .unlocked),
            ("buy", { $0.purchaseOutcome = .unavailable }, .unlocked),
            ("buy", { $0.purchaseOutcome = .failed("private") }, .unlocked),
            ("buy", { $0.purchaseOutcome = .unlocked }, .unlocked),
            ("restore", { $0.restoreOutcome = .noPurchase }, .unlocked),
            ("restore", { $0.restoreOutcome = .failed("private") }, .unlocked),
            ("restore", { $0.restoreOutcome = .restored }, .restored)
        ]
        for (action, configure, expected) in cases {
            let fake = MacUnlockUIFake(); fake.grantsOnSuccess = false; configure(fake)
            let state = MacUnlockSheetState(purchases: fake)
            if action != "load" { await state.load() }
            let entered = expectation(description: "held \(action)")
            fake.onEnter = { entered.fulfill() }; fake.holds = true
            let work = Task { await self.perform(action, on: state) }
            await fulfillment(of: [entered], timeout: 1)
            let completionChanges = OSAllocatedUnfairLock(initialState: 0)
            withObservationTracking { _ = state.completionRequested } onChange: {
                completionChanges.withLock { $0 += 1 }
            }
            fake.macUnlocked = true; state.reconcileOwnership()
            XCTAssertFalse(state.completionRequested, "ownership reconciliation waits for operation admission")
            fake.release(); await work.value
            XCTAssertEqual(state.phase, expected, "live approval must survive held \(action)")
            XCTAssertTrue(state.completionRequested, "held \(action) must request fresh-approval completion")
            XCTAssertEqual(completionChanges.withLock { $0 }, 1)
            for _ in 0..<3 {
                withObservationTracking { _ = state.completionRequested } onChange: {
                    completionChanges.withLock { $0 += 1 }
                }
                state.reconcileOwnership()
                XCTAssertEqual(state.phase, expected)
                XCTAssertTrue(state.completionRequested)
                XCTAssertEqual(completionChanges.withLock { $0 }, 1, "repeated reconciliation must not issue another completion")
            }
            fake.macUnlocked = false; state.reconcileOwnership()
            XCTAssertFalse(state.completionRequested)
            XCTAssertFalse(state.isOwned)
            let retainedOffer = action == "load" && fake.offerFails ? nil : fake.offer
            XCTAssertEqual(state.phase, retainedOffer.map(MacUnlockSheetState.Phase.ready) ?? .unavailable)
        }
    }

    func test_cachedOwnershipDuringHeldUnsuccessfulRestore_keepsTruthfulOutcome_withoutCompletion() async {
        for (outcome, expected) in [(MacUnlockRestoreOutcome.noPurchase, MacUnlockSheetState.Phase.restoreNoPurchase),
                                    (.failed("private"), .failed)] {
            let fake = MacUnlockUIFake(); fake.macUnlocked = true; fake.restoreOutcome = outcome
            let state = MacUnlockSheetState(purchases: fake); await state.load()
            let entered = expectation(description: "held cached restore")
            fake.onEnter = { entered.fulfill() }; fake.holds = true
            let work = Task { await state.restore() }
            await fulfillment(of: [entered], timeout: 1)
            state.reconcileOwnership(); fake.release(); await work.value
            state.reconcileOwnership()
            XCTAssertEqual(state.phase, expected)
            XCTAssertTrue(state.isOwned); XCTAssertFalse(state.completionRequested)
        }
    }

    func test_latestRefundWhileHeld_preventsStaleCompletion_evenWhenOperationReportsSuccess() async {
        for action in ["load", "buy", "restore"] {
            let fake = MacUnlockUIFake(); fake.grantsOnSuccess = false
            fake.purchaseOutcome = .unlocked; fake.restoreOutcome = .restored
            let state = MacUnlockSheetState(purchases: fake)
            if action != "load" { await state.load() }
            let entered = expectation(description: "held then refunded \(action)")
            fake.onEnter = { entered.fulfill() }; fake.holds = true
            let work = Task { await self.perform(action, on: state) }
            await fulfillment(of: [entered], timeout: 1)
            fake.macUnlocked = true; state.reconcileOwnership()
            fake.macUnlocked = false; state.reconcileOwnership()
            fake.release(); await work.value; state.reconcileOwnership()
            XCTAssertFalse(state.isOwned); XCTAssertFalse(state.completionRequested)
            XCTAssertEqual(state.phase, action == "load" ? .ready(fake.offer!) : .failed)
        }
    }

    private func perform(_ action: String, on state: MacUnlockSheetState) async {
        switch action { case "load": await state.load(); case "buy": await state.buy(); default: await state.restore() }
    }

    func test_pendingLaterOwnership_reconcilesWithoutAnotherPurchase() async {
        let fake = MacUnlockUIFake(); fake.purchaseOutcome = .pending
        let state = MacUnlockSheetState(purchases: fake)
        await state.load(); await state.buy()
        state.reconcileOwnership(); XCTAssertEqual(state.phase, .pending)
        fake.macUnlocked = true; state.reconcileOwnership()
        XCTAssertEqual(state.phase, .unlocked)
        XCTAssertEqual(fake.purchaseCalls, 1)
    }
}

@MainActor @Observable
final class MacUnlockUIFake: MacUnlockPurchaseProviding {
    var macUnlocked = false
    var channel: BuildChannel = .unknown
    var offer: MacUnlockOffer? = MacUnlockOffer(displayPrice: "€ 0,60")
    var offerFails = false
    var purchaseOutcome: MacUnlockPurchaseOutcome = .cancelled
    var restoreOutcome: MacUnlockRestoreOutcome = .noPurchase
    var offerCalls = 0; var purchaseCalls = 0; var restoreCalls = 0
    var grantsOnSuccess = true
    var holds = false
    var onEnter: (() -> Void)?
    private var continuation: CheckedContinuation<Void, Never>?
    enum Failure: Error { case unavailable }
    private func wait() async {
        onEnter?()
        if holds { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { holds = false; continuation?.resume(); continuation = nil }
    func macUnlockOffer() async throws -> MacUnlockOffer? {
        offerCalls += 1; await wait()
        if offerFails { throw Failure.unavailable }; return offer
    }
    func buyMacUnlock() async -> MacUnlockPurchaseOutcome {
        purchaseCalls += 1; await wait()
        if grantsOnSuccess && purchaseOutcome == .unlocked { macUnlocked = true }; return purchaseOutcome
    }
    func restoreMacUnlock() async -> MacUnlockRestoreOutcome {
        restoreCalls += 1; await wait()
        if grantsOnSuccess && restoreOutcome == .restored { macUnlocked = true }; return restoreOutcome
    }
}

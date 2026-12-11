import XCTest
@testable import YourPods

/// After an in-app Pro purchase the server hears of it only from RevenueCat's webhook. For
/// `proPurchaseWindow` a "pending" answer about that account is the server catching up, never a pause.
@MainActor
final class ProPurchaseWindowTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var store: EntitlementStore!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "ProPurchaseWindowTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .testFlight, build: "26.10.0(9)")
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        store = nil
        defaults = nil
        try await super.tearDown()
    }

    func test_aPendingAnswerInsideTheWindow_isTheServerCatchingUp() {
        store.recordAccountTier("pending", isPro: false, account: "me@example.com", now: t0.addingTimeInterval(-10))
        XCTAssertTrue(store.isAccountLocked("me@example.com"), "precondition: the sign-in said pending")
        store.recordPurchasedPro(account: "Me@Example.com", now: t0)
        XCTAssertFalse(store.isAccountLocked("me@example.com"), "RevenueCat raised it")
        store.recordAccountLocked(account: "me@example.com", now: t0.addingTimeInterval(60))
        store.recordAccountTier("pending", isPro: false, account: "me@example.com", now: t0.addingTimeInterval(120))
        XCTAssertFalse(store.isAccountLocked("me@example.com"), "a 403 or a pending session inside the window pauses nothing")
        store.recordAccountLocked(account: "me@example.com",
                                  now: t0.addingTimeInterval(EntitlementStore.proPurchaseWindow + 1))
        XCTAssertTrue(store.isAccountLocked("me@example.com"), "EDGE: after the window the server's word stands")
    }

    func test_theWindow_coversOnlyTheAccountThatBought() {
        store.recordPurchasedPro(account: "me@example.com", now: t0)
        store.recordAccountLocked(account: "other@example.com", now: t0.addingTimeInterval(1))
        XCTAssertTrue(store.isAccountLocked("other@example.com"))
    }

    func test_aProAnswerInsideTheWindow_isRecordedAsUsual() {
        store.recordPurchasedPro(account: "me@example.com", now: t0)
        store.recordAccountTier("pro", isPro: true, account: "me@example.com", now: t0.addingTimeInterval(5))
        XCTAssertFalse(store.isAccountLocked("me@example.com"))
    }

    /// EDGE: the window is half-open. At its end the server's word stands again, and a pending session answer is read as one.
    func test_EDGE_aPendingSessionAnswerAfterTheWindow_locksTheAccountAgain() {
        store.recordPurchasedPro(account: "me@example.com", now: t0)
        store.recordAccountTier("pending", isPro: false, account: "me@example.com",
                                now: t0.addingTimeInterval(EntitlementStore.proPurchaseWindow - 1))
        XCTAssertFalse(store.isAccountLocked("me@example.com"), "the last second inside the window")
        store.recordAccountTier("pending", isPro: false, account: "me@example.com",
                                now: t0.addingTimeInterval(EntitlementStore.proPurchaseWindow))
        XCTAssertTrue(store.isAccountLocked("me@example.com"), "at the end of the window the session's pending stands")
    }

    /// A sync that resumes inside the window waits for the session to say pro (`ProConfirmation`); the window decides.
    func test_isFinishingProPurchase_isTrueOnlyInsideTheWindowOfTheAccountThatBought() {
        XCTAssertFalse(store.isFinishingProPurchase(account: "me@example.com", now: t0), "no purchase recorded")
        store.recordPurchasedPro(account: "Me@Example.com", now: t0)
        XCTAssertTrue(store.isFinishingProPurchase(account: "me@example.com", now: t0.addingTimeInterval(1)))
        XCTAssertTrue(store.isFinishingProPurchase(account: " ME@example.com ", now: t0.addingTimeInterval(EntitlementStore.proPurchaseWindow - 1)),
                      "spelled however the profile spells it")
        XCTAssertFalse(store.isFinishingProPurchase(account: "me@example.com", now: t0.addingTimeInterval(EntitlementStore.proPurchaseWindow)),
                       "EDGE: half-open, as the pending rules are")
        XCTAssertFalse(store.isFinishingProPurchase(account: "other@example.com", now: t0.addingTimeInterval(1)), "another account")
    }

    /// The 403 hook (`SyncAdmission.serverReportedAccountLocked`) reads the active account and calls `recordAccountLocked`
    /// with no date, so it gets the window with the real clock.
    func test_serverReportedAccountLocked_insideTheWindow_pausesNothing() {
        store.activeAccount = { "me@example.com" }
        store.recordPurchasedPro(account: "me@example.com")
        store.serverReportedAccountLocked()
        XCTAssertFalse(store.isAccountLocked("me@example.com"))
    }
}

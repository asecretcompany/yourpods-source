import XCTest
@testable import YourPods

/// The card's price and trial come from one product: RevenueCat's for a held account, the card product's otherwise.
final class YourPodsCardPricingTests: XCTestCase {
    private let week = ProductIntroOffer(unit: .week, value: 1, isFreeTrial: true, isEligible: true)
    private let month = ProductIntroOffer(unit: .month, value: 1, isFreeTrial: true, isEligible: true)

    func test_priceAndTrial_comeFromTheSameProduct_table() {
        let card = ProCardOffer(price: "$2.00", isEarlyAdopterPrice: true, trial: week)
        let rows: [(name: String, held: Bool, rcPrice: String?, accountTrial: ProductIntroOffer?, price: String?, trial: ProductIntroOffer?)] = [
            ("held, RevenueCat priced, its product has no trial", true, "$3.00", nil, "$3.00", nil),
            ("held, RevenueCat priced, its own trial", true, "$3.00", month, "$3.00", month),
            ("held, no RevenueCat price yet: the card product's price and trial", true, nil, month, "$2.00", week),
            ("no account: the card product", false, "$3.00", month, "$2.00", week),
        ]
        for row in rows {
            let shown = YourPodsCardScreen.proOffer(heldAccount: row.held, revenueCatPrice: row.rcPrice,
                                                    accountTrial: row.accountTrial, card: card)
            XCTAssertEqual(shown.price, row.price, row.name)
            XCTAssertEqual(shown.trial, row.trial, row.name)
        }
    }

    /// The Ultra tier follows the card's price table: RevenueCat's for a held account that has it, StoreKit's otherwise, and no tier with
    /// neither. `BuildChannel.unknown` draws no tier whatever else is true: it behaves like the Mac.
    func test_ultraTier_price_followsTheHeldAccount_andNoTierOnAnUnknownChannel_table() {
        let rows: [(name: String, channel: BuildChannel, held: Bool, rcPrice: String?, cardPrice: String?, expected: String?)] = [
            ("no account, StoreKit price", .appStore, false, nil, "$1.00", "$1.00"),
            ("no account, StoreKit price, RevenueCat's is ignored", .appStore, false, "$0.90", "$1.00", "$1.00"),
            ("no account, no StoreKit price: no tier", .appStore, false, "$0.90", nil, nil),
            ("held, RevenueCat priced", .appStore, true, "$0.90", "$1.00", "$0.90"),
            ("held, RevenueCat not loaded: the card's StoreKit price keeps the tier", .appStore, true, nil, "$1.00", "$1.00"),
            ("held, neither price: no tier", .appStore, true, nil, nil, nil),
            ("TestFlight draws the tier", .testFlight, false, nil, "$1.00", "$1.00"),
            ("Debug draws the tier", .development, true, "$0.90", "$1.00", "$0.90"),
            ("unknown channel, no account: no tier", .unknown, false, nil, "$1.00", nil),
            ("unknown channel, held, both prices: no tier", .unknown, true, "$0.90", "$1.00", nil),
        ]
        for row in rows {
            XCTAssertEqual(
                YourPodsCardScreen.ultraPrice(channel: row.channel, heldAccount: row.held, revenueCatPrice: row.rcPrice,
                                              cardPrice: row.cardPrice),
                row.expected, row.name)
        }
    }

    /// Pro's button is off while a call runs, and while the held account's Ultra purchase waits for Ask to Buy: a second request in the
    /// same subscription group must not start (the plan screen's `isUltraPurchasePending` rule). The other lines leave it on.
    func test_proButton_isOff_whileWorking_andWhileUltraWaitsForApproval_table() {
        let rows: [(name: String, working: Bool, notice: SetupUltraNotice?, disabled: Bool)] = [
            ("idle, no line", false, nil, false),
            ("idle, not yet", false, .notYet, false),
            ("idle, not sold in this build", false, .notSoldInThisBuild, false),
            ("idle, waiting for approval", false, .waitingForApproval, true),
            ("working, no line", true, nil, true),
            ("working, waiting for approval", true, .waitingForApproval, true),
        ]
        for row in rows {
            XCTAssertEqual(YourPodsCardScreen.proButtonDisabled(isWorking: row.working, ultraNotice: row.notice), row.disabled,
                           row.name)
        }
    }

    /// Get Ultra stays under "not yet" and "not sold in this build", so a tap asks the server again: a failed fetch or a 429 must not
    /// leave the wrong reason for good. Under "waiting for approval" there is no Get Ultra, because a tap would ask to buy again.
    func test_getUltra_staysUnderTheNotYetLines_butNotWhileWaitingForApproval_table() {
        let rows: [(notice: SetupUltraNotice?, shows: Bool)] = [
            (nil, true), (.notYet, true), (.notSoldInThisBuild, true), (.waitingForApproval, false),
        ]
        for row in rows {
            XCTAssertEqual(YourPodsCardScreen.showsGetUltra(under: row.notice), row.shows, String(describing: row.notice))
        }
    }

    func test_theCard_looksUpTheTrialOfRevenueCatsProduct() throws {
        let source = try String(contentsOf: SourceScanning.repoRoot()
            .appendingPathComponent("YourPods/YourPods/Views/SyncSetup/YourPodsCardScreen.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("subscriptionManager.currentProductID"), "the card follows RevenueCat's product, as ProPaywallView does")
        XCTAssertTrue(source.contains("entitlements.proTrial(productID:"), "and asks StoreKit for that product's trial")
        XCTAssertFalse(source.contains("trial: proOffer?.trial"), "no line pairs RevenueCat's price with the card product's trial")
    }

    /// A sandbox purchase of Pro must work, so the card never trades Pro's button for "can't be bought in this
    /// build" by channel. Whether the account may buy is the server's answer at purchase time (`SyncSetupConnector.buyPro`).
    func test_theCard_offersProInEveryChannel() throws {
        let source = try String(contentsOf: SourceScanning.repoRoot()
            .appendingPathComponent("YourPods/YourPods/Views/SyncSetup/YourPodsCardScreen.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("proPurchaseAvailable"), "Pro's button is not hidden by build channel")
        XCTAssertTrue(source.contains("await flow.startPro()"), "and the button is still there")
    }
}

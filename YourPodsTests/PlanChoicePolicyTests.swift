import SwiftUI
import UIKit
import XCTest
@testable import YourPods

/// The pure decisions behind "Choose Pro or Ultra". Each test is one table over inputs and the expected
/// answer, so a failure names the row.
final class PlanChoicePolicyTests: XCTestCase {

    private let appleSheetPlan = UltraOfferState.plan(place: .appStore, date: .none, manage: .none)

    // MARK: - SetupUltraRoute

    func test_setupRoute_followsTheHeldAccountsOfferState() throws {
        let webLink = try XCTUnwrap(UltraOfferPolicy.ultraAccountURL)
        let plan = appleSheetPlan

        let rows: [(name: String, state: UltraOfferState, sessionSaysUltra: Bool, isSandboxBuild: Bool, expected: SetupUltraRoute)] = [
            ("Buy: Apple's upgrade, so buy", .buy, false, false, .buy),
            ("an Ultra plan: connect", plan, false, false, .connect),
            ("Pro billed on the web, no link: connect, never buy in the app", .webBilledPro(link: nil), false, false, .connect),
            ("Pro billed on the web, US link: connect", .webBilledPro(link: webLink), false, false, .connect),
            ("a purchase RevenueCat already shows: connect, never buy twice", .confirming(waitingForApproval: false), false, false, .connect),
            ("Ask to Buy pending: nothing connects, the approval line shows", .confirming(waitingForApproval: true), false, false,
             .unavailable(.waitingForApproval)),
            ("session says Ultra, no subscription shown (hand grant or lag): connect", .nothing, true, false, .connect),
            ("session says Ultra on a sandbox build: connect", .nothing, true, true, .connect),
            ("nothing to buy on an App Store build: not yet", .nothing, false, false, .unavailable(.notYet)),
            ("nothing to buy on a sandbox build: not sold in this build", .nothing, false, true, .unavailable(.notSoldInThisBuild)),
        ]

        for row in rows {
            XCTAssertEqual(
                SetupUltraRoute.from(state: row.state, sessionSaysUltra: row.sessionSaysUltra, isSandboxBuild: row.isSandboxBuild),
                row.expected, row.name)
        }
    }

    /// The yearly plan: a Buy that survives every other check becomes "choose your plan", carrying both App Store
    /// prices, only when the server's flag is on (`UltraOfferPolicy.offersYearly`) and the store has the yearly price. Every other route,
    /// including the Connect that RevenueCat's paid-awaiting-server check makes of a Buy, is kept as it is.
    func test_setupRoute_offersThePlanChoice_onlyForBuyWithTheFlagAndTheYearlyPrice() {
        let yearly = UltraYearlyPrice(display: "$8.50", savingPercent: 29)
        let choice = SetupUltraRoute.choosePlan(UltraPlanChoice(monthlyPrice: "$1.00", yearly: yearly))
        func offer(yearlyOpen: Bool?) -> AccountUltraOffer {
            AccountUltraOffer(appStoreSalesOpen: true, appStoreSandboxOk: true, proVia: nil, subscription: nil, appStoreYearlyOpen: yearlyOpen)
        }
        let rows: [(name: String, route: SetupUltraRoute, state: UltraOfferState, offer: AccountUltraOffer?, monthly: String?,
                    yearly: UltraYearlyPrice?, expected: SetupUltraRoute)] = [
            ("Buy, the flag on, both prices: choose the plan", .buy, .buy, offer(yearlyOpen: true), "$1.00", yearly, choice),
            ("Buy, the flag off: monthly, as before", .buy, .buy, offer(yearlyOpen: false), "$1.00", yearly, .buy),
            ("Buy, no flag (an older server): monthly", .buy, .buy, offer(yearlyOpen: nil), "$1.00", yearly, .buy),
            ("Buy, the flag on, no yearly price: monthly", .buy, .buy, offer(yearlyOpen: true), "$1.00", nil, .buy),
            ("EDGE: Buy, the flag on, no monthly price: monthly", .buy, .buy, offer(yearlyOpen: true), nil, yearly, .buy),
            ("Buy, no answer: monthly", .buy, .buy, nil, "$1.00", yearly, .buy),
            ("RevenueCat already shows Ultra (Buy made Connect): connect, never ask", .connect, .buy, offer(yearlyOpen: true),
             "$1.00", yearly, .connect),
            ("not yet: stays", .unavailable(.notYet), .nothing, offer(yearlyOpen: true), "$1.00", yearly, .unavailable(.notYet)),
            ("waiting for approval: stays", .unavailable(.waitingForApproval), .confirming(waitingForApproval: true),
             offer(yearlyOpen: true), "$1.00", yearly, .unavailable(.waitingForApproval)),
        ]
        for row in rows {
            XCTAssertEqual(SetupUltraRoute.offeringThePlans(row.route, state: row.state, offer: row.offer, monthlyPrice: row.monthly,
                                                            yearlyPrice: row.yearly), row.expected, row.name)
        }
    }

    // MARK: - UltraPlanCardPolicy

    private func card(channel: BuildChannel = .appStore, price: String? = "$1.00", hasUltraAccount: Bool = true, hasSavedAccount: Bool = false,
                      offersChoice: Bool = false, state: UltraOfferState? = .nothing, offerLoaded: Bool = true,
                      isSandboxBuild: Bool = false, needsSignIn: Bool = false) -> UltraPlanCardContent {
        UltraPlanCardPolicy.content(channel: channel, price: price, hasUltraAccount: hasUltraAccount, hasSavedAccount: hasSavedAccount,
                                    offersChoice: offersChoice, state: state, offerLoaded: offerLoaded, isSandboxBuild: isSandboxBuild,
                                    needsSignIn: needsSignIn)
    }

    func test_planCard_drawsByBuildChannelPriceAndAccount() throws {
        let webLink = try XCTUnwrap(UltraOfferPolicy.ultraAccountURL)
        let plan = appleSheetPlan

        let rows: [(name: String, actual: UltraPlanCardContent, expected: UltraPlanCardContent)] = [
            // A channel that cannot distinguish sandbox from production hides the card.
            ("unknown channel, active account, Buy", card(channel: .unknown, state: .buy), .hidden),
            ("unknown channel, no account", card(channel: .unknown, hasUltraAccount: false), .hidden),
            ("unknown channel, saved account", card(channel: .unknown, hasUltraAccount: false, hasSavedAccount: true), .hidden),

            // No price, no card.
            ("no price, no account", card(price: nil, hasUltraAccount: false), .hidden),
            ("no price, active account, Buy", card(price: nil, state: .buy), .hidden),
            ("no price, saved account", card(price: nil, hasUltraAccount: false, hasSavedAccount: true), .hidden),

            // No active YourPods account: the offer state is not consulted.
            ("no account and none saved", card(hasUltraAccount: false, state: nil, offerLoaded: false), .getUltra(needsAccount: true)),
            ("no account, sandbox build", card(hasUltraAccount: false, isSandboxBuild: true), .getUltra(needsAccount: true)),
            ("a YourPods profile saved, another active", card(hasUltraAccount: false, hasSavedAccount: true), .switchAccount),
            ("a profile saved, the choice not offered (today)", card(hasUltraAccount: false, hasSavedAccount: true, offersChoice: false),
             .switchAccount),
            ("a profile saved, the choice offered", card(hasUltraAccount: false, hasSavedAccount: true, offersChoice: true),
             .chooseHowToUse),
            ("no profile saved, the choice offered: no choice to make, the account step comes first",
             card(hasUltraAccount: false, hasSavedAccount: false, offersChoice: true), .getUltra(needsAccount: true)),
            // The Ultra-only mode (`hasUltraAccount` true with another profile active): the offer model, as for an active account.
            ("the Ultra-only mode, Buy", card(hasUltraAccount: true, hasSavedAccount: true, state: .buy), .getUltra(needsAccount: false)),
            ("the Ultra-only mode, nothing to buy, offer loaded",
             card(hasUltraAccount: true, hasSavedAccount: true, state: .nothing, offerLoaded: true), .unavailable(.notYet)),
            ("the Ultra-only mode, the choice offered: never the choice, the mode is in effect",
             card(hasUltraAccount: true, hasSavedAccount: true, offersChoice: true, state: .buy), .getUltra(needsAccount: false)),

            // The Ultra-only account whose session is gone: the line that says to sign in again, never a purchase button,
            // whatever the offer says (with the session gone the offer cannot be trusted, and Ultra is off).
            ("the Ultra-only mode signed out, Buy", card(hasUltraAccount: true, hasSavedAccount: true, state: .buy, needsSignIn: true),
             .signInAgain),
            ("the Ultra-only mode signed out, nothing to buy",
             card(hasUltraAccount: true, hasSavedAccount: true, state: .nothing, offerLoaded: true, needsSignIn: true), .signInAgain),
            ("the Ultra-only mode signed out, the offer not loaded",
             card(hasUltraAccount: true, hasSavedAccount: true, state: .nothing, offerLoaded: false, needsSignIn: true), .signInAgain),
            ("the Ultra-only mode signed out, no offer model injected",
             card(hasUltraAccount: true, hasSavedAccount: true, state: nil, needsSignIn: true), .signInAgain),
            ("the Ultra-only mode signed out, a purchase being confirmed",
             card(hasUltraAccount: true, hasSavedAccount: true, state: .confirming(waitingForApproval: false), needsSignIn: true), .signInAgain),
            ("the Ultra-only mode signed out, Ultra on", card(hasUltraAccount: true, hasSavedAccount: true, state: plan, needsSignIn: true),
             .signInAgain),
            ("the Ultra-only mode signed out, the choice offered", card(hasUltraAccount: true, hasSavedAccount: true, offersChoice: true,
             state: .buy, needsSignIn: true), .signInAgain),
            ("unknown channel, signed out", card(channel: .unknown, hasUltraAccount: true, hasSavedAccount: true, state: .buy, needsSignIn: true), .hidden),
            ("no price, signed out", card(price: nil, hasUltraAccount: true, hasSavedAccount: true, state: .buy, needsSignIn: true), .hidden),
            ("EDGE: no Ultra account, yet a sign-in reported needed (the resolver never says so without the mode): the account path",
             card(hasUltraAccount: false, needsSignIn: true), .getUltra(needsAccount: true)),

            // An active account follows UltraOfferModel.state.
            ("active account, no offer model injected", card(state: nil), .hidden),
            ("active account, Buy", card(state: .buy), .getUltra(needsAccount: false)),
            ("active account whose profile is also saved: Buy, not switch", card(hasSavedAccount: true, state: .buy),
             .getUltra(needsAccount: false)),
            ("confirming, waiting for approval", card(state: .confirming(waitingForApproval: true)),
             .confirming(waitingForApproval: true)),
            ("confirming, not waiting", card(state: .confirming(waitingForApproval: false)),
             .confirming(waitingForApproval: false)),
            ("Ultra already on", card(state: plan), .hidden),
            ("Pro billed on the web", card(state: .webBilledPro(link: nil)), .hidden),
            ("Pro billed on the web, US link", card(state: .webBilledPro(link: webLink)), .hidden),
            ("nothing to buy, offer loaded", card(state: .nothing, offerLoaded: true), .unavailable(.notYet)),
            ("nothing to buy, offer loaded, sandbox build", card(state: .nothing, offerLoaded: true, isSandboxBuild: true),
             .unavailable(.notSoldInThisBuild)),
        ]

        for row in rows {
            XCTAssertEqual(row.actual, row.expected, row.name)
        }
    }

    func test_planCard_activeAccount_beforeTheOfferLoads_isLoading() {
        let rows: [(name: String, actual: UltraPlanCardContent)] = [
            ("App Store build", card(state: .nothing, offerLoaded: false)),
            ("sandbox build", card(state: .nothing, offerLoaded: false, isSandboxBuild: true)),
        ]

        for row in rows {
            XCTAssertEqual(row.actual, .loading, row.name)
        }
    }

    // MARK: - PlanRowPolicy ("Settings rows")

    /// The Settings row remains visible until every plan it offers is dismissed.
    func test_planRow_showsUntilEveryOfferedPlanIsHidden() {
        let rows: [(name: String, isPro: Bool, proDismissed: Bool, ultraDismissed: Bool, offersUltra: Bool, shows: Bool)] = [
            ("Pro, both plans", true, false, false, true, false),
            ("Pro, both plans, both hidden", true, true, true, true, false),
            ("Pro, unknown channel", true, false, false, false, false),
            ("both plans, nothing hidden", false, false, false, true, true),
            ("both plans, Pro hidden before this build: shows once more for Ultra", false, true, false, true, true),
            ("both plans, Ultra hidden only", false, false, true, true, true),
            ("both plans, both hidden", false, true, true, true, false),
            ("unknown channel, nothing hidden", false, false, false, false, true),
            ("unknown channel, Pro hidden", false, true, false, false, false),
            ("unknown channel, Ultra hidden only", false, false, true, false, true),
            ("unknown channel, both hidden", false, true, true, false, false),
        ]

        for row in rows {
            XCTAssertEqual(
                PlanRowPolicy.showsRow(isPro: row.isPro, proDismissed: row.proDismissed, ultraDismissed: row.ultraDismissed,
                                       offersUltra: row.offersUltra),
                row.shows, row.name)
        }
    }

    // MARK: - UltraLearnMorePolicy

    func test_learnMore_showsOnlyWhenEnabled_andOnTheUSStorefront() {
        let rows: [(enabled: Bool, storefront: String?, expected: Bool)] = [
            (true, "USA", true),
            (true, "GBR", false),
            (true, nil, false),
            (true, "usa", false),
            (false, "USA", false),
            (false, nil, false),
        ]

        for row in rows {
            XCTAssertEqual(UltraLearnMorePolicy.showsLink(isEnabled: row.enabled, storefrontCountryCode: row.storefront), row.expected,
                           "isEnabled \(row.enabled), storefront \(row.storefront ?? "nil")")
        }

        XCTAssertFalse(UltraLearnMorePolicy.isEnabled, "ships switched off until the page is live")
        XCTAssertEqual(UltraLearnMorePolicy.url?.absoluteString, "https://yourpods.app/ultra")
    }

    // MARK: - The plan copy

    /// The eleven catalog keys of the choose-a-plan words: ten `PlanChoiceCopy` members and `SyncSetupCopy.ultraNext`.
    private static let planCopyKeys = [
        "plans.title", "plans.row.title", "plans.row.hint",
        "plans.ultra.get", "plans.ultra.get.hint", "plans.ultra.learnMore",
        "plans.ultra.notYet", "plans.ultra.notSoldInThisBuild", "plans.ultra.cardLine",
        "plans.restoreBySigningIn", "plans.doNotShow.hint",
        "syncSetup.account.ultraNext",
    ]

    /// Every key is in the app catalog, with an English value and a translated unit in each of the five shipped languages. No English value
    /// says "credit" (Ultra works on an allowance) or "ad" or "ads" (the app makes no claim about advertising); "Upgrade" must still pass.
    func test_planCopy_everyKeyIsInTheCatalog_withFiveTranslations() throws {
        let catalog = try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings")
        let strings = LocalizationCatalogFixture.strings(in: catalog)
        let adWord = try NSRegularExpression(pattern: "\\bads?\\b", options: [.caseInsensitive])

        for key in Self.planCopyKeys {
            guard let entry = strings[key] as? [String: Any] else {
                XCTFail("\(key) is not in the app catalog")
                continue
            }
            XCTAssertFalse((entry["comment"] as? String ?? "").isEmpty, "\(key) has no comment for the translator")
            let localizations = entry["localizations"] as? [String: Any] ?? [:]

            func value(_ language: String) -> String? {
                let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any]
                guard let text = unit?["value"] as? String, !text.isEmpty else { return nil }
                return text
            }

            guard let english = value("en") else {
                XCTFail("\(key) has no English value")
                continue
            }
            XCTAssertFalse(english.localizedCaseInsensitiveContains("credit"), "\(key): \(english)")
            XCTAssertNil(adWord.firstMatch(in: english, range: NSRange(english.startIndex..., in: english)), "\(key): \(english)")

            for language in ["de", "es", "fr", "it", "nl"] {
                let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any]
                XCTAssertEqual(unit?["state"] as? String, "translated", "\(key) is not translated into \(language)")
                XCTAssertNotNil(value(language), "\(key) has no \(language) value")
            }
        }
    }

    /// The Swift members carry the keys the catalog test above checks, and the notice maps each `SetupUltraNotice` to its line.
    func test_planCopy_membersCarryTheCataloguedKeys_andTheNoticeMapsEachCase() {
        let members: [LocalizedStringResource] = [
            PlanChoiceCopy.title, PlanChoiceCopy.rowTitle, PlanChoiceCopy.rowHint,
            PlanChoiceCopy.getUltra, PlanChoiceCopy.getUltraNeedsAccountHint, PlanChoiceCopy.learnMore,
            PlanChoiceCopy.notYet, PlanChoiceCopy.ultraNotSoldInThisBuild, PlanChoiceCopy.ultraCardLine,
            PlanChoiceCopy.restoreBySigningIn, PlanChoiceCopy.doNotShowHint,
            SyncSetupCopy.ultraNext,
        ]
        XCTAssertEqual(members.map(\.key), Self.planCopyKeys)

        let notices: [(notice: SetupUltraNotice, key: String)] = [
            (.notYet, "plans.ultra.notYet"),
            (.notSoldInThisBuild, "plans.ultra.notSoldInThisBuild"),
            (.waitingForApproval, "ultra.offer.waitingForApproval"),
        ]
        for row in notices {
            XCTAssertEqual(PlanChoiceCopy.notice(row.notice).key, row.key, "\(row.notice)")
        }
    }

    // MARK: - UltraPlanCard's news

    /// The Ultra card says what the account's last purchase or restore came to by the Ultra offer sheet's own rules
    /// (`UltraOfferContent.news`): Get Ultra is that sheet's offer (Buy), which draws every message, so a failed purchase shows on it.
    /// While a purchase is being confirmed, the lines show, and a message only once overdue and only one `messageUnderRestore` allows.
    /// The other contents say nothing more. The card's body draws exactly `lines` and `message`, and VoiceOver hears the same.
    func test_ultraPlanCard_drawsAFailedPurchaseMessage_onTheGetUltraCard_byTheOfferSheetsRules() {
        let cases: [(name: String, content: UltraPlanCardContent, message: UltraOfferModel.Message?, overdue: Bool,
                     lines: [String], shown: String?)] = [
            ("a failed purchase on Get Ultra", .getUltra(needsAccount: false), .purchaseFailed, false, [], "ultra.offer.purchaseFailed"),
            ("another account on Get Ultra", .getUltra(needsAccount: false), .otherAccount, false, [], "ultra.offer.otherAccount"),
            ("no message on Get Ultra", .getUltra(needsAccount: false), nil, false, [], nil),
            ("confirming, not overdue: no message", .confirming(waitingForApproval: false), .restoreFailed, false,
             ["ultra.offer.confirming"], nil),
            ("EDGE: overdue drops a purchase's failure", .confirming(waitingForApproval: false), .purchaseFailed, true,
             ["ultra.offer.confirmingOverdue", "ultra.offer.confirmingSandbox"], nil),
            ("overdue keeps a restore's answer", .confirming(waitingForApproval: false), .nothingToRestore, true,
             ["ultra.offer.confirmingOverdue", "ultra.offer.confirmingSandbox"], "ultra.offer.nothingToRestore"),
            ("Ask to Buy: no message", .confirming(waitingForApproval: true), .restoreFailed, true, ["ultra.offer.waitingForApproval"], nil),
            ("not yet: nothing", .unavailable(.notYet), .purchaseFailed, false, [], nil),
            ("switch account: nothing", .switchAccount, .purchaseFailed, false, [], nil),
            ("choose how to use: nothing more to say", .chooseHowToUse, .purchaseFailed, false, [], nil),
            ("loading: nothing", .loading, .purchaseFailed, false, [], nil),
            ("signed out of the Ultra-only account: nothing more to say", .signInAgain, .purchaseFailed, false, [], nil),
        ]
        for c in cases {
            let news = UltraPlanCard.news(for: c.content, message: c.message, isOverdue: c.overdue, isSandboxBuild: true)
            XCTAssertEqual(news.lines.map(\.key), c.lines, c.name)
            XCTAssertEqual(news.message?.key, c.shown, c.name)
        }
    }

    // MARK: - The yearly plan on the Ultra card

    /// The card shows the plan choice only on Get Ultra for an Ultra account, whose answer is in (`.getUltra(needsAccount: false)`), and
    /// only while the model offers the yearly plan. Get Ultra before an account exists (no server answer yet) and every other content
    /// stay monthly, as before.
    func test_ultraPlanCard_showsTheYearlyPlan_onlyOnGetUltraForAnAccount() {
        let yearly = UltraYearlyPrice(display: "$8.50", savingPercent: 29)
        let contents: [(name: String, content: UltraPlanCardContent, shows: Bool)] = [
            ("Get Ultra for an account", .getUltra(needsAccount: false), true),
            ("Get Ultra before an account: no server answer yet", .getUltra(needsAccount: true), false),
            ("confirming", .confirming(waitingForApproval: false), false),
            ("waiting for approval", .confirming(waitingForApproval: true), false),
            ("loading", .loading, false),
            ("not yet", .unavailable(.notYet), false),
            ("switch account", .switchAccount, false),
            ("choose how to use", .chooseHowToUse, false),
            ("sign in again", .signInAgain, false),
            ("hidden", .hidden, false),
        ]
        for row in contents {
            XCTAssertEqual(UltraPlanCard.yearlyShown(for: row.content, yearlyPrice: yearly), row.shows ? yearly : nil, row.name)
            XCTAssertNil(UltraPlanCard.yearlyShown(for: row.content, yearlyPrice: nil), "\(row.name): the model offers no yearly plan")
        }
    }

    // MARK: - UltraLearnMoreLink

    /// An enabled link reads the storefront from the first frame. A `.task` on empty content never runs, so a link that drew nothing until
    /// it knew the storefront would never learn it: it holds a placeholder for the task to attach to. (Verified by mutation: without the
    /// placeholder this times out.)
    @MainActor
    func test_learnMoreLink_whenEnabled_readsTheStorefrontOnce_beforeItDrawsAnything() throws {
        let appStore = FakeAppStoreClient()
        let read = expectation(description: "the storefront is read")
        read.assertForOverFulfill = true
        appStore.state.withLock {
            $0.storefrontCode = "USA"
            $0.onStorefront = { read.fulfill() }
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "UltraLearnMoreLinkTests-\(UUID().uuidString)"))
        let entitlements = EntitlementStore(defaults: defaults, appStore: appStore, channel: .development)

        // Inside a stack, as on the cards: as the root of a hosting controller, even empty content runs its task.
        let host = UIHostingController(rootView: VStack {
            Text(verbatim: "Ultra")
            UltraLearnMoreLink(isEnabled: true)
        }.environment(entitlements))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        wait(for: [read], timeout: 5)
        XCTAssertEqual(appStore.state.withLock { $0.storefrontRequests }, 1)
    }
}

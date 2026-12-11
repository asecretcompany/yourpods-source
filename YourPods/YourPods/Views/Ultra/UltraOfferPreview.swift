#if DEBUG
import SwiftUI

/// DEBUG builds only: the simulator seam for the Ultra offer. Launched with `-ultraOfferPreview <state>`, the app
/// builds its `UltraOfferModel` from canned dependencies instead of the live ones: a signed-in account, a canned `GET /account/ultra`
/// answer, the session, a canned price and the storefront. The real row, sheet and plan line then draw from the real policy, with no
/// account, network or StoreKit. Nothing here turns Ultra on: the canned session never says Ultra, and the Ultra store is untouched.
///
/// At launch the app shows one of three things (`Host`): the Settings account pane, where the row sits beside the Pro row; the plan line
/// for the two plan states (its real call site is behind the Ultra store's flag, which is off here); or, with
/// `-ultraOfferPreviewOpensSheet`, the offer sheet itself, opened at its bottom with `-ultraOfferPreviewScrollToBottom`.
///
/// `buyYearly` is Buy with the yearly plan offered: the server's flag is on and the store has a canned yearly price
/// that saves 29% against twelve monthly payments. `-ultraOfferPreview buyYearly -ultraOfferPreviewOpensSheet` opens the sheet with
/// the plan choice.
enum UltraOfferPreview {
    /// The states the seam can show, named as on the command line.
    enum Scenario: String, CaseIterable {
        case buy, buyNoPrice, confirming, waitingForApproval, webBilledUS, webBilledOther, planAppStore, planWeb, paidAwaitingServer
        case confirmingOverdue, confirmingOverdueSandbox
        case buyYearly
    }

    /// The canned yearly price of `buyYearly`: it saves 29% against twelve monthly payments.
    static let yearlyPrice = UltraYearlyPrice(display: "$8.50", savingPercent: 29)

    /// The canned renewal (or end) date of the plan states.
    static let renewalDate = Date(timeIntervalSince1970: 1_798_000_000)
    /// The canned manage link of the web-billed plan.
    static let webManageURL = URL(string: "https://account.yourpods.app/#ultra")

    /// The state named after `-ultraOfferPreview`, or nil when there is none or it is not one of `Scenario`.
    static func scenario(in arguments: [String] = ProcessInfo.processInfo.arguments) -> Scenario? {
        guard let flag = arguments.firstIndex(of: "-ultraOfferPreview"), arguments.indices.contains(flag + 1) else { return nil }
        return Scenario(rawValue: arguments[flag + 1])
    }

    /// Whether the offer sheet opens scrolled to its bottom (`-ultraOfferPreviewScrollToBottom`).
    /// A screenshot at the largest text size then shows Subscribe, Restore, the links and "Don't show again" without a tap.
    static func scrollsToBottom(in arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        arguments.contains("-ultraOfferPreviewScrollToBottom")
    }

    /// Whether the app opens the offer sheet at launch instead of the Settings account pane.
    static func opensSheet(in arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        arguments.contains("-ultraOfferPreviewOpensSheet")
    }

    /// The canned dependencies for `scenario`. The purchase answers `.purchased` (or `.pending` for Ask to Buy). Only the two overdue
    /// states have a session client, which answers "not Ultra"; the others have none, so a purchase stays confirming. Nothing is recorded
    /// or applied.
    static func dependencies(for scenario: Scenario, isMac: Bool) -> UltraOfferModel.Dependencies {
        let offer = offer(for: scenario)
        let storefront = scenario == .webBilledOther ? "GBR" : "USA"
        let price: String? = scenario == .buyNoPrice ? nil : "$1.00"
        let purchase: UltraPurchaseOutcome = scenario == .waitingForApproval ? .pending : .purchased
        let channel: BuildChannel = switch scenario {
        case .confirmingOverdue: .appStore
        case .confirmingOverdueSandbox: .testFlight
        default: .development
        }
        let overdue = scenario == .confirmingOverdue || scenario == .confirmingOverdueSandbox
        let session: (any YourPodsAccountAPI)? = overdue ? CannedSessionAPI() : nil
        let yearly: UltraYearlyPrice? = scenario == .buyYearly ? yearlyPrice : nil
        return UltraOfferModel.Dependencies(
            offerAPI: { CannedOfferAPI(offer: offer) },
            sessionAPI: { session },
            activeAccountID: { "ultra-offer-preview" },
            sessionSaysUltra: { false },
            // `paidAwaitingServer`: RevenueCat says the listener has paid and the session does not say Ultra (a relaunch inside the
            // webhook window). With no session client the state stays confirming, "being confirmed"; nothing turns Ultra on. The two
            // overdue states are the same, but the session has been asked once and answered "not Ultra" (`confirmingIsOverdue`):
            // `confirmingOverdue` on an App Store build, `confirmingOverdueSandbox` on a TestFlight build.
            rcHasUltraEntitlement: { [.paidAwaitingServer, .confirmingOverdue, .confirmingOverdueSandbox].contains(scenario) },
            channel: { channel },
            storefrontCountryCode: { storefront },
            ultraDisplayPrice: { price },
            ultraYearlyPrice: { yearly },
            retryOfferingIfMissing: {},
            purchase: { _ in purchase },
            restore: { .cancelled },
            recordPurchase: { _ in },
            applySession: { _ in },
            sleep: { _ in },
            now: { Date() },
            isMac: isMac)
    }

    /// Loads the canned answer, as Settings does, and for the two confirming states buys, so the model reaches them the way a purchase does.
    @MainActor
    static func drive(_ model: UltraOfferModel, for scenario: Scenario) async {
        await model.settingsAppeared()
        if scenario == .confirming || scenario == .waitingForApproval {
            await model.buy()
        }
    }

    private static func offer(for scenario: Scenario) -> AccountUltraOffer {
        switch scenario {
        case .buy, .buyNoPrice, .confirming, .waitingForApproval, .paidAwaitingServer, .confirmingOverdue, .confirmingOverdueSandbox:
            AccountUltraOffer(appStoreSalesOpen: true, appStoreSandboxOk: true, proVia: nil, subscription: nil)
        case .buyYearly:
            AccountUltraOffer(appStoreSalesOpen: true, appStoreSandboxOk: true, proVia: nil, subscription: nil, appStoreYearlyOpen: true)
        case .webBilledUS, .webBilledOther:
            AccountUltraOffer(appStoreSalesOpen: true, appStoreSandboxOk: true, proVia: "stripe", subscription: nil)
        case .planAppStore:
            AccountUltraOffer(appStoreSalesOpen: true, appStoreSandboxOk: true, proVia: "app_store", subscription: .init(
                status: "active", renewsAt: renewalDate, cancelAtPeriodEnd: false, via: "app_store",
                manageUrl: URL(string: "https://apps.apple.com/account/subscriptions")))
        case .planWeb:
            AccountUltraOffer(appStoreSalesOpen: true, appStoreSandboxOk: true, proVia: "stripe", subscription: .init(
                status: "active", renewsAt: renewalDate, cancelAtPeriodEnd: true, via: "stripe", manageUrl: webManageURL))
        }
    }

    /// What the app shows over its root at launch with the seam on.
    enum Cover { case settings, planLine }

    /// Applied at the app root, inside its environment chain: with `-ultraOfferPreview`, it drives the model to the named state and then
    /// shows the Settings account pane or the plan line over the root (an overlay, not a presentation, so it inherits the environment on
    /// every platform), or presents the offer sheet. Without the argument it does nothing.
    struct Host: ViewModifier {
        let model: UltraOfferModel
        @State private var cover: Cover?
        @State private var showsSheet = false

        func body(content: Content) -> some View {
            content
                .overlay {
                    switch cover {
                    case .settings?:
                        SettingsView(pane: .syncAndAccount)
                    case .planLine?:
                        NavigationStack { Form { Section { UltraPlanLine() } } }
                    case nil:
                        EmptyView()
                    }
                }
                .task {
                    guard let scenario = UltraOfferPreview.scenario() else { return }
                    await UltraOfferPreview.drive(model, for: scenario)
                    if UltraOfferPreview.opensSheet() {
                        showsSheet = true
                    } else if scenario == .planAppStore || scenario == .planWeb {
                        cover = .planLine
                    } else {
                        cover = .settings
                    }
                }
                .sheet(isPresented: $showsSheet) {
                    UltraOfferSheet(onDoNotShowAgain: { showsSheet = false })
                        .environment(model)
                        .defaultScrollAnchor(UltraOfferPreview.scrollsToBottom() ? .bottom : nil)
                }
        }
    }
}

/// The canned `GET /account/ultra`.
private struct CannedOfferAPI: UltraAccountAPI {
    let offer: AccountUltraOffer
    func accountUltra() async throws -> AccountUltraOffer { offer }
}

/// The canned `/auth/session` of the overdue states: a Pro account the server has not given Ultra. It never says Ultra, and the seam
/// applies nothing it answers.
private struct CannedSessionAPI: YourPodsAccountAPI {
    func validateSession() async throws -> ProSessionResponse {
        let json = #"{"user": {"id": "ultra-offer-preview", "email": "preview@example.invalid"}, "accountTier": "pro", "isPro": true, "ultra": false}"#
        return try JSONDecoder().decode(ProSessionResponse.self, from: Data(json.utf8))
    }

    func submitSyncUnlockProof(_ proof: SyncUnlockProof) async throws -> SyncUnlockProofResult {
        throw URLError(.unsupportedURL)
    }
}
#endif

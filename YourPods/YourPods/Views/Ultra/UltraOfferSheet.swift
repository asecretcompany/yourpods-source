import SwiftUI

/// The sheet that offers YourPods Ultra: `UltraOfferSection` in a scroll view with a close button. Settings
/// presents it (a later task); it reads the offer model from the environment and closes itself once there is nothing to offer: when the
/// account has a plan (Ultra is on) or the offer is gone. It never closes while a purchase is being confirmed, because that is the
/// screen the listener is waiting on.
///
/// The model is read as an optional, because a macOS sheet inherits no environment. With no model there is nothing to show, and the
/// sheet closes.
struct UltraOfferSheet: View {
    private let onDoNotShowAgain: () -> Void
    @Environment(UltraOfferModel.self) private var model: UltraOfferModel?
    @Environment(\.dismiss) private var dismiss

    /// `onDoNotShowAgain` is called when the listener asks not to see the offer again; it is the presenter's to hide the row and close.
    init(onDoNotShowAgain: @escaping () -> Void) {
        self.onDoNotShowAgain = onDoNotShowAgain
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                UltraOfferSection(onDoNotShowAgain: onDoNotShowAgain)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }
                }
            }
        }
        // A Mac sheet is a window: at least the size of the app's other account sheets (`SyncSetupView`, the account form's privacy sheet).
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
        .onChange(of: model?.state, initial: true) { old, new in
            // The sheet sees the change, so it says so: the model announces nothing.
            if Self.announcesUltraIsOn(from: old, to: new, ultraIsOn: model?.ultraIsOn ?? false) {
                AccessibilityNotification.Announcement(Self.confirmedAnnouncement()).post()
            }
            if Self.shouldDismiss(for: new) { dismiss() }
        }
    }

    /// Whether the sheet has nothing left to show: a plan, no offer, or no model. Buy, confirming and web-billed Pro keep it open.
    nonisolated static func shouldDismiss(for state: UltraOfferState?) -> Bool {
        switch state {
        case .buy, .confirming, .webBilledPro: false
        case .plan, .nothing, nil: true
        }
    }

    /// Whether the change from `old` to `new` is the server confirming the purchase: the sheet was confirming, is not any more, and
    /// the session says Ultra. The state alone cannot tell: confirming usually turns into nothing first (the session says Ultra before
    /// the plan's reload lands), and an account switch or sign-out makes that same change with Ultra off.
    nonisolated static func announcesUltraIsOn(from old: UltraOfferState?, to new: UltraOfferState?, ultraIsOn: Bool) -> Bool {
        guard ultraIsOn, case .confirming? = old else { return false }
        if case .confirming? = new { return false }
        return true
    }

    /// "YourPods Ultra is on." at high priority, so the sheet closing right after it does not cut it off.
    static func confirmedAnnouncement() -> AttributedString {
        var spoken = AttributedString(String(localized: UltraOfferCopy.confirmed))
        spoken.accessibilitySpeechAnnouncementPriority = .high
        return spoken
    }
}

#if DEBUG
/// An offer answer for the previews, with no network.
private struct PreviewOfferAPI: UltraAccountAPI {
    let offer: AccountUltraOffer
    func accountUltra() async throws -> AccountUltraOffer { offer }
}

/// A model built from fake dependencies, as the tests build one: it knows one signed-in account and answers `offer`.
@MainActor
private func previewModel(offer: AccountUltraOffer, storefront: String = "USA",
                          purchase: UltraPurchaseOutcome = .purchased, yearlyPrice: UltraYearlyPrice? = nil) -> UltraOfferModel {
    UltraOfferModel(dependencies: .init(
        offerAPI: { PreviewOfferAPI(offer: offer) },
        sessionAPI: { nil },
        activeAccountID: { "preview" },
        sessionSaysUltra: { false },
        rcHasUltraEntitlement: { false },
        channel: { .appStore },
        storefrontCountryCode: { storefront },
        ultraDisplayPrice: { "$1.00" },
        ultraYearlyPrice: { yearlyPrice },
        retryOfferingIfMissing: {},
        purchase: { _ in purchase },
        restore: { .purchased },
        recordPurchase: { _ in },
        applySession: { _ in },
        sleep: { _ in },
        now: { Date() },
        isMac: false))
}

private let previewSalesOpen = AccountUltraOffer(appStoreSalesOpen: true, appStoreSandboxOk: true, proVia: nil, subscription: nil)
private let previewWebBilled = AccountUltraOffer(appStoreSalesOpen: true, appStoreSandboxOk: true, proVia: "stripe", subscription: nil)

#Preview("Buy") {
    let model = previewModel(offer: previewSalesOpen)
    UltraOfferSheet(onDoNotShowAgain: {})
        .environment(model)
        .task { await model.settingsAppeared() }
}

#Preview("Buy, with the yearly plan") {
    let model = previewModel(offer: AccountUltraOffer(appStoreSalesOpen: true, appStoreSandboxOk: true, proVia: nil, subscription: nil,
                                                      appStoreYearlyOpen: true),
                             yearlyPrice: UltraYearlyPrice(display: "$8.50", savingPercent: 29))
    UltraOfferSheet(onDoNotShowAgain: {})
        .environment(model)
        .task { await model.settingsAppeared() }
}

#Preview("Confirming") {
    let model = previewModel(offer: previewSalesOpen)
    UltraOfferSheet(onDoNotShowAgain: {})
        .environment(model)
        .task {
            await model.settingsAppeared()
            await model.buy()
        }
}

#Preview("Waiting for approval") {
    let model = previewModel(offer: previewSalesOpen, purchase: .pending)
    UltraOfferSheet(onDoNotShowAgain: {})
        .environment(model)
        .task {
            await model.settingsAppeared()
            await model.buy()
        }
}

#Preview("Pro billed on the web, with the link") {
    let model = previewModel(offer: previewWebBilled)
    UltraOfferSheet(onDoNotShowAgain: {})
        .environment(model)
        .task { await model.settingsAppeared() }
}

#Preview("Pro billed on the web, no link") {
    let model = previewModel(offer: previewWebBilled, storefront: "GBR")
    UltraOfferSheet(onDoNotShowAgain: {})
        .environment(model)
        .task { await model.settingsAppeared() }
}
#endif

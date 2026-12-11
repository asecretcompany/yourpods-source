import OSLog
import SwiftUI

/// Screen 3a: the Sync tier (one-time Sync Unlock, no yearly fee), the Pro tier (yearly subscription), the Ultra
/// tier (monthly subscription) and the sign-in link. Prices come from StoreKit before a sign-in and from RevenueCat
/// for a signed-in account. While the held account's Ultra offer includes the yearly plan, Get Ultra asks which plan in a dialog first.
struct YourPodsCardScreen: View {
    let flow: SyncSetupFlow
    let notice: YourPodsCardNotice?
    @Environment(EntitlementStore.self) private var entitlements
    @Environment(SubscriptionManager.self) private var subscriptionManager
    @State private var syncPrice: String?
    @State private var proOffer: ProCardOffer?
    /// The trial of RevenueCat's product, which a signed-in account is sold.
    @State private var accountTrial: ProductIntroOffer?
    /// Ultra's price from StoreKit, which a listener with no account is shown (RevenueCat does not run before a sign-in).
    @State private var ultraCardPrice: String?
    /// The feature icons share one width, so the titles start at the same edge whatever symbol sits before them.
    @ScaledMetric(relativeTo: .subheadline) private var featureIconWidth: CGFloat = 24

    private static let logger = Logger(subsystem: "com.yourpods", category: "sync-setup")

    /// What `.task(id:)` re-reads the account's trial for.
    private struct AccountTrialRequest: Hashable {
        let held: Bool
        let productID: String?
    }

    /// The Pro line's price and trial, from one product. A signed-in account is priced by the server's
    /// choice of offering (`earlyAdopterPricingEligible`), through RevenueCat, and shown that product's trial; before a
    /// sign-in, or until RevenueCat has a price, the card's StoreKit product with its own trial.
    static func proOffer(heldAccount: Bool, revenueCatPrice: String?, accountTrial: ProductIntroOffer?,
                         card: ProCardOffer?) -> (price: String?, trial: ProductIntroOffer?) {
        if heldAccount, let revenueCatPrice { return (revenueCatPrice, accountTrial) }
        return (card?.price, card?.trial)
    }

    /// The Ultra tier's price, or nil when the tier is not drawn. A held account is priced by RevenueCat once it has the
    /// Ultra product, as `proOffer` prices Pro, and by the card's StoreKit price until then, so the tier and its notice never vanish
    /// while RevenueCat loads. The tier requires a price and a known StoreKit environment.
    static func ultraPrice(channel: BuildChannel, heldAccount: Bool, revenueCatPrice: String?, cardPrice: String?) -> String? {
        guard channel != .unknown else { return nil }
        if heldAccount, let revenueCatPrice { return revenueCatPrice }
        return cardPrice
    }

    /// Whether Pro's button is off: while a call runs, and while the held account's Ultra purchase waits for Ask to Buy, so a second
    /// request in the same subscription group never starts (as the plan screen's `ProPaywallView.isUltraPurchasePending`).
    /// `SyncSetupFlow.startPro` refuses in that state too.
    static func proButtonDisabled(isWorking: Bool, ultraNotice: SetupUltraNotice?) -> Bool {
        isWorking || ultraNotice == .waitingForApproval
    }

    /// Whether Get Ultra draws beside the held account's notice. It stays under "not yet" and "not sold in this
    /// build", where a tap clears the line and asks the server again, so a failed fetch or a 429 does not leave the wrong reason for
    /// good. Under "waiting for approval" there is none: a tap would ask to buy again.
    static func showsGetUltra(under notice: SetupUltraNotice?) -> Bool {
        notice != .waitingForApproval
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                SyncSetupHeader(title: SyncChoiceCopy.yourPodsCardTitle, subtitle: SyncChoiceCopy.yourPodsCardLine)
                if notice == .needsUnlockOrPro {
                    Label {
                        Text(SyncChoiceCopy.yourPodsNeedsUnlockOrPro)
                    } icon: {
                        Image(systemName: "info.circle").accessibilityHidden(true)
                    }
                    .font(.callout)
                    // It appears after the sign-in the listener just finished, away from the button pressed: VoiceOver is told,
                    // as `SyncSetupErrorLine` does.
                    .onAppear {
                        AccessibilityNotification.Announcement(String(localized: SyncChoiceCopy.yourPodsNeedsUnlockOrPro)).post()
                    }
                }
                if let error = flow.errorMessage {
                    SyncSetupErrorLine(message: error)
                }
                // Every button below is off while a call runs; this says why.
                if flow.isWorking {
                    ProgressView()
                        .accessibilityLabel("Connecting…")
                }
                syncTier
                proTier
                ultraTier
                Button { flow.signIn() } label: { Text(SyncChoiceCopy.yourPodsSignIn) }
                    .disabled(flow.isWorking)
            }
            .padding()
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .task {
            // StoreKit only before a sign-in.
            syncPrice = await entitlements.syncUnlockPriceForSetup()
            proOffer = await entitlements.proCardOffer()
            ultraCardPrice = await entitlements.ultraCardPrice()
        }
        .task(id: AccountTrialRequest(held: flow.heldAccount != nil, productID: subscriptionManager.currentProductID)) {
            await loadAccountTrial()
        }
        // Get Ultra while the yearly plan is offered: which plan, before anything is bought. Each button is named by
        // the plan picker's own row label, yearly first; Cancel buys nothing.
        .confirmationDialog(Text(UltraOfferCopy.planChoose), isPresented: ultraPlanChoiceIsPresented, titleVisibility: .visible,
                            presenting: flow.ultraPlanChoice) { choice in
            ForEach(UltraPlanPicker.order, id: \.self) { plan in
                Button(UltraPlanPicker.rowLabel(for: plan, monthlyPrice: choice.monthlyPrice, yearly: choice.yearly)) {
                    Task { await flow.buyUltra(plan: plan) }
                }
            }
            Button("Cancel", role: .cancel) { flow.cancelUltraPlanChoice() }
        }
    }

    /// The plan question is up while the flow holds one; dismissing it is Cancel.
    private var ultraPlanChoiceIsPresented: Binding<Bool> {
        Binding(get: { flow.ultraPlanChoice != nil },
                set: { presented in if !presented { flow.cancelUltraPlanChoice() } })
    }

    /// The trial of RevenueCat's product for a signed-in account, as `ProPaywallView.loadAccountTrial()` reads it.
    private func loadAccountTrial() async {
        guard flow.heldAccount != nil, let productID = subscriptionManager.currentProductID else {
            accountTrial = nil
            return
        }
        let trial = await entitlements.proTrial(productID: productID)
        // `.task(id:)` cancels this when the product or the account changes: an old answer must not overwrite a newer one.
        guard !Task.isCancelled else {
            Self.logger.debug("⟦setup⟧ YourPods card: the trial lookup for \(productID, privacy: .public) was cancelled; dropping its answer")
            return
        }
        accountTrial = trial
    }

    private var syncTier: some View {
        TierCard(name: SyncChoiceCopy.syncTierName,
                 price: SyncChoiceCopy.syncTierPrice(price: syncPrice, unlocked: entitlements.syncUnlocked)) {
            Text(SyncChoiceCopy.syncTierBody)
                .fixedSize(horizontal: false, vertical: true)
            Button { Task { await flow.startWithSync() } } label: {
                Text(SyncChoiceCopy.syncTierButton).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(flow.isWorking)
        }
    }

    /// The trial reaches the price line and the button only through `SyncChoiceCopy`, which reads a trial it cannot
    /// write out as no trial.
    private var proTier: some View {
        let shown = Self.proOffer(heldAccount: flow.heldAccount != nil, revenueCatPrice: subscriptionManager.localizedPrice,
                                  accountTrial: accountTrial, card: proOffer)
        return TierCard(name: SyncChoiceCopy.proTierName,
                        price: SyncChoiceCopy.proTierPrice(price: shown.price, trial: shown.trial)) {
            if flow.heldAccount == nil, proOffer?.isEarlyAdopterPrice == true {
                Text(SyncChoiceCopy.proEarlyAdopter)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text(SyncChoiceCopy.proHeadline)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Text(SyncChoiceCopy.proBody)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(SyncChoiceCopy.proFeatures.filter(\.onCard)) { feature in
                Label {
                    Text(feature.title)
                } icon: {
                    Image(systemName: feature.symbol)
                        .frame(width: featureIconWidth)
                        .accessibilityHidden(true)
                }
                .font(.subheadline)
            }
            // Offered in every build: a TestFlight build may sell Pro to an account the server
            // allows, and the purchase asks the server first, so an account it does not allow is told on the card.
            Button { Task { await flow.startPro() } } label: {
                Text(SyncChoiceCopy.proButton(price: shown.price, trial: shown.trial)).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(Self.proButtonDisabled(isWorking: flow.isWorking, ultraNotice: flow.ultraNotice))
        }
    }

    /// The Ultra tier includes any notice for the held account. Keep the button available for a retry unless a purchase waits for approval.
    @ViewBuilder private var ultraTier: some View {
        if let price = Self.ultraPrice(channel: entitlements.channel, heldAccount: flow.heldAccount != nil,
                                       revenueCatPrice: subscriptionManager.ultraDisplayPrice, cardPrice: ultraCardPrice) {
            TierCard(name: UltraOfferCopy.title, price: UltraOfferCopy.price(price)) {
                Text(PlanChoiceCopy.ultraCardLine)
                    .fixedSize(horizontal: false, vertical: true)
                if let notice = flow.ultraNotice {
                    Text(PlanChoiceCopy.notice(notice))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        // It appears after a tap, away from where VoiceOver is: it is told, as with the card's other notice.
                        .onAppear {
                            AccessibilityNotification.Announcement(String(localized: PlanChoiceCopy.notice(notice))).post()
                        }
                }
                if Self.showsGetUltra(under: flow.ultraNotice) {
                    UltraAIDisclosure()
                    Button { Task { await flow.startUltra() } } label: {
                        Text(PlanChoiceCopy.getUltra).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(flow.isWorking)
                    .accessibilityLabel(UltraOfferCopy.buyAccessibilityLabel(price: price))
                    .accessibilityInputLabels([Text(PlanChoiceCopy.getUltra)])
                }
                UltraLearnMoreLink()
            }
        }
    }
}

/// One tier on the YourPods card: its name (a header) and price, then its content. At accessibility sizes the price
/// goes under the name: beside it, a long price ("Yearly subscription") broke mid-word.
struct TierCard<Content: View>: View {
    let name: LocalizedStringResource
    let price: LocalizedStringResource
    @ViewBuilder let content: Content

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var stacksVertically: Bool { dynamicTypeSize.isAccessibilitySize }

    private var headerLayout: AnyLayout {
        stacksVertically ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                         : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerLayout {
                Text(name)
                    .font(.title3.bold())
                    .accessibilityAddTraits(.isHeader)
                if !stacksVertically { Spacer() }
                Text(price)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.tint)
                    .multilineTextAlignment(stacksVertically ? .leading : .trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            content
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.gray.opacity(0.1)))
    }
}
